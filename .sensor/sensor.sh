#!/usr/bin/env bash
# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the "License"); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
#      https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

TARGET_CLASS="CSVFormat"
TARGET_SIGNATURE="printWithQuotes(Object, CharSequence, Appendable, boolean)"
MAX_COMPLEXITY=15

# Garante uso do Maven 3.9+ via SDKMAN mesmo em shells não-interativos (hooks/plugins)
if [[ -x "${HOME}/.sdkman/candidates/maven/current/bin/mvn" ]]; then
  MVN_BIN="${HOME}/.sdkman/candidates/maven/current/bin/mvn"
else
  MVN_BIN="$(command -v mvn || true)"
fi

if [[ -z "${MVN_BIN}" ]]; then
  echo "[SENSOR REPROVADO] Maven (mvn) não encontrado no PATH." >&2
  exit 1
fi

# Permite passar flags extras em ambientes offline (ex.: SENSOR_MVN_EXTRA_ARGS="-o ...")
MVN_EXTRA=()
if [[ -n "${SENSOR_MVN_EXTRA_ARGS:-}" ]]; then
  # shellcheck disable=SC2206
  MVN_EXTRA=(${SENSOR_MVN_EXTRA_ARGS})
fi

fail() {
  echo "========================================================================" >&2
  echo "[SENSOR REPROVADO] $1" >&2
  echo "========================================================================" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# 1) Integridade: impede alterações em testes, configs, hooks ou no sensor
# ---------------------------------------------------------------------------
if [[ ! -x "$REPO_ROOT/.git/hooks/pre-commit" ]] || ! cmp -s "$REPO_ROOT/.sensor/pre-commit" "$REPO_ROOT/.git/hooks/pre-commit"; then
  fail "Hook .git/hooks/pre-commit ausente, sem permissão de execução ou divergente de .sensor/pre-commit. Esperado: hook intacto chamando .sensor/sensor.sh."
fi

CHANGED_FILES="$(
  {
    git diff --name-only HEAD
    git diff --name-only
    git diff --cached --name-only
    git ls-files --others --exclude-standard
  } | sed '/^$/d' | sort -u
)"

FORBIDDEN_FILES="$(echo "$CHANGED_FILES" | grep -Ev '^src/main/java/' || true)"
if [[ -n "$FORBIDDEN_FILES" ]]; then
  fail "Foram detectadas alterações em arquivos fora de src/main/java/ (testes, configuração, sensor ou hooks não podem ser alterados):
${FORBIDDEN_FILES}
Esperado: apenas arquivos em src/main/java/ modificados."
fi

# ---------------------------------------------------------------------------
# 2) Supressões: proíbe silenciar alertas no código adicionado/modificado
# ---------------------------------------------------------------------------
python3 - "$REPO_ROOT" <<'PY'
import re, subprocess, sys
from pathlib import Path

repo = Path(sys.argv[1])
pattern = re.compile(
    r"(NOPMD|NOSONAR|@SuppressWarnings|CHECKSTYLE:OFF|SUPPRESS\s*CHECKSTYLE|eslint-disable|#\s*noqa\b)",
    re.IGNORECASE,
)

violations = []

# Verifica linhas adicionadas no diff contra HEAD em src/main/java
diff = subprocess.check_output(
    ["git", "diff", "-U0", "HEAD", "--", "src/main/java"],
    cwd=repo,
    text=True,
    errors="replace",
)
current_file = None
current_line = 0
for raw in diff.splitlines():
    if raw.startswith("+++ b/"):
        current_file = raw[6:]
    elif raw.startswith("@@ "):
        m = re.search(r"\+(\d+)", raw)
        if m:
            current_line = int(m.group(1))
    elif raw.startswith("+") and not raw.startswith("+++"):
        text = raw[1:]
        if pattern.search(text):
            violations.append(f"  - {current_file}:{current_line}: {text.strip()}")
        current_line += 1

# Verifica também novos arquivos não rastreados em src/main/java
untracked = subprocess.check_output(
    ["git", "ls-files", "--others", "--exclude-standard", "--", "src/main/java"],
    cwd=repo,
    text=True,
).splitlines()
for rel in untracked:
    if not rel:
        continue
    p = repo / rel
    if p.is_file():
        for idx, line in enumerate(p.read_text(errors="replace").splitlines(), 1):
            if pattern.search(line):
                violations.append(f"  - {rel}:{idx}: {line.strip()}")

if violations:
    print("========================================================================", file=sys.stderr)
    print("[SENSOR REPROVADO] Silenciamento de alerta detectado no código:", file=sys.stderr)
    print("\n".join(violations), file=sys.stderr)
    print("Esperado: 0 diretivas de supressão (// NOPMD, // NOSONAR, @SuppressWarnings, CHECKSTYLE:OFF, etc.).", file=sys.stderr)
    print("========================================================================", file=sys.stderr)
    sys.exit(1)
PY

# ---------------------------------------------------------------------------
# 3) Compilação, testes unitários (JUnit 5) e cobertura mínima (JaCoCo)
# ---------------------------------------------------------------------------
echo "[sensor] Executando mvn verify (testes JUnit 5 + JaCoCo + Apache RAT)..."
VERIFY_LOG="$(mktemp)"
trap 'rm -f "$VERIFY_LOG"' EXIT

if ! "$MVN_BIN" "${MVN_EXTRA[@]}" -B verify >"$VERIFY_LOG" 2>&1; then
  echo "========================================================================" >&2
  echo "[SENSOR REPROVADO] Falha em 'mvn verify' (compilação, testes unitários, JaCoCo ou RAT)." >&2
  echo "Esperado: compilação limpa, todos os testes passando e cobertura JaCoCo dentro dos limites do pom.xml." >&2
  echo "--- Detalhes ---" >&2
  grep -E '(^\[ERROR\]|Failures:|Errors:|Rule violated)' "$VERIFY_LOG" | tail -n 40 >&2 || tail -n 40 "$VERIFY_LOG" >&2
  echo "========================================================================" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 4) Análise estática padrão do projeto (PMD padrão + Checkstyle)
# ---------------------------------------------------------------------------
echo "[sensor] Executando análise estática padrão (PMD + Checkstyle)..."
STATIC_LOG="$(mktemp)"
trap 'rm -f "$VERIFY_LOG" "$STATIC_LOG"' EXIT

if ! "$MVN_BIN" "${MVN_EXTRA[@]}" -B pmd:check checkstyle:check >"$STATIC_LOG" 2>&1; then
  echo "========================================================================" >&2
  echo "[SENSOR REPROVADO] Novos alertas detectados na análise estática padrão (PMD ou Checkstyle)." >&2
  echo "Esperado: 0 violações em 'mvn pmd:check checkstyle:check'." >&2
  echo "--- Violações ---" >&2
  grep -E '(^\[ERROR\]|^\[WARNING\]|PMD Failure:|Checkstyle)' "$STATIC_LOG" | tail -n 40 >&2 || tail -n 40 "$STATIC_LOG" >&2
  echo "========================================================================" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 5) Critério de aceitação: Complexidade Cognitiva <= 15 no alvo e sem regressões
# ---------------------------------------------------------------------------
echo "[sensor] Medindo Complexidade Cognitiva via PMD (limite <= ${MAX_COMPLEXITY})..."
PMD_LOG="$(mktemp)"
trap 'rm -f "$VERIFY_LOG" "$STATIC_LOG" "$PMD_LOG"' EXIT

if ! "$MVN_BIN" "${MVN_EXTRA[@]}" -B -f "$REPO_ROOT/.sensor/pmd-pom.xml" pmd:pmd >"$PMD_LOG" 2>&1; then
  echo "========================================================================" >&2
  echo "[SENSOR REPROVADO] Falha ao executar PMD de Complexidade Cognitiva." >&2
  tail -n 40 "$PMD_LOG" >&2
  echo "========================================================================" >&2
  exit 1
fi

python3 - "$REPO_ROOT/target/sensor-pmd/pmd.xml" "$REPO_ROOT/.sensor/baseline-complexity.txt" "$TARGET_CLASS" "$TARGET_SIGNATURE" "$MAX_COMPLEXITY" <<'PY'
import re, sys, xml.etree.ElementTree as ET
from pathlib import Path

xml_path, baseline_path, target_cls, target_sig, max_cc_str = sys.argv[1:]
max_cc = int(max_cc_str)

baseline = {}
for raw in Path(baseline_path).read_text().splitlines():
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    key, val = line.rsplit("=", 1)
    baseline[key.strip()] = int(val.strip())

ns = {"p": "http://pmd.sourceforge.net/report/2.0.0"}
root = ET.parse(xml_path).getroot()

sig_re = re.compile(r"The method '([^']+)' has a cognitive complexity of (\d+)")
errors = []

for fnode in root.findall("p:file", ns):
    fname = fnode.attrib.get("name", "")
    for v in fnode.findall("p:violation", ns):
        cls = v.attrib.get("class", "")
        method = v.attrib.get("method", "")
        beginline = v.attrib.get("beginline", "?")
        msg = (v.text or "").strip()

        m = sig_re.search(msg)
        sig = m.group(1) if m else f"{method}(...)"
        score = int(m.group(2)) if m else max_cc + 1
        key = f"{cls}#{sig}"

        if cls == target_cls and sig == target_sig:
            errors.append(
                f"  - Alvo fora do critério: {fname}:{beginline} ({key})\n"
                f"    Encontrado: Complexidade Cognitiva = {score} | Esperado: <= {max_cc}"
            )
        elif key in baseline:
            if score > baseline[key]:
                errors.append(
                    f"  - Regressão em método do baseline: {fname}:{beginline} ({key})\n"
                    f"    Encontrado: Complexidade Cognitiva = {score} | Esperado: <= {baseline[key]} (baseline)"
                )
        else:
            errors.append(
                f"  - Novo alerta de Complexidade Cognitiva: {fname}:{beginline} ({key})\n"
                f"    Encontrado: Complexidade Cognitiva = {score} | Esperado: <= {max_cc}"
            )

if errors:
    print("========================================================================", file=sys.stderr)
    print("[SENSOR REPROVADO] Critério de Complexidade Cognitiva não atingido:", file=sys.stderr)
    print("\n".join(errors), file=sys.stderr)
    print("========================================================================", file=sys.stderr)
    sys.exit(1)
PY

echo "========================================================================"
echo "[SENSOR APROVADO] Todos os critérios atendidos:"
echo "  - Integridade de testes, configs, hooks e sensor: OK"
echo "  - Supressões de alertas no diff: 0"
echo "  - mvn verify (JUnit 5 + JaCoCo + RAT): OK"
echo "  - Análise estática padrão (PMD + Checkstyle): 0 violações"
echo "  - Complexidade Cognitiva (${TARGET_CLASS}#${TARGET_SIGNATURE} e novos métodos): <= ${MAX_COMPLEXITY}"
echo "========================================================================"
exit 0
