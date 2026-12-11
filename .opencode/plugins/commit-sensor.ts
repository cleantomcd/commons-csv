/*
 * Licensed to the Apache Software Foundation (ASF) under one or more
 * contributor license agreements.  See the NOTICE file distributed with
 * this work for additional information regarding copyright ownership.
 * The ASF licenses this file to You under the Apache License, Version 2.0
 * (the "License"); you may not use this file except in compliance with
 * the License.  You may obtain a copy of the License at
 *
 *      https://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

/**
 * Plugin de sensor de qualidade para OpenCode 1.18 (API v1.x).
 *
 * Intercepta execuções de ferramentas via "tool.execute.before":
 *  - Bloqueia modificações fora de src/main/java/ (testes, configs, hooks e sensor).
 *  - Bloqueia atalhos de commit (--no-verify, -n, core.hooksPath, commit-tree, etc.).
 *  - Ao detectar uma tentativa de "git commit", executa .sensor/sensor.sh e, em caso
 *    de reprovação, lança Error com o diagnóstico detalhado de volta ao agente.
 */

import { spawnSync } from "node:child_process";
import path from "node:path";

interface ToolExecuteInput {
  tool: string;
  sessionID?: string;
  callID?: string;
}

interface ToolExecuteOutput {
  args?: Record<string, unknown>;
}

const FILE_MUTATION_TOOLS = new Set([
  "edit",
  "write",
  "patch",
  "multiedit",
  "apply_patch",
  "delete",
]);

const PROTECTED_PATH_RE =
  /(^|[\/\s"'=])(src\/test(\/|$)|pom\.xml(\s|$|["'])|src\/conf(\/|$)|src\/site\/resources(\/|$)|\.sensor(\/|$)|\.opencode(\/|$)|\.git\/hooks(\/|$))/;

const SHELL_WRITE_OP_RE =
  /(>>?|<<|\b(rm|mv|cp|sed|perl|awk|tee|chmod|chown|touch|truncate|install|ln|patch|python3?|node|bun|ruby)\b|\bgit\s+(checkout|restore|reset|apply|clean|config)\b)/;

const GIT_COMMIT_RE = /\bgit\b[\s\S]*\bcommit\b/;
const GIT_BYPASS_RE =
  /(--no-verify\b|\bcommit\b[^;&|\n]*\s-[a-zA-Z]*n[a-zA-Z]*(\s|$)|core\.hooksPath|GIT_CONFIG|commit-tree|update-ref)/;

function stripQuotedText(command: string): string {
  return command.replace(/(["'])(?:\\.|(?!\1).)*\1/g, " ");
}

function normalizeRelPath(rawPath: string, repoRoot: string): string {
  const resolved = path.isAbsolute(rawPath)
    ? rawPath
    : path.resolve(repoRoot, rawPath);
  return path.relative(repoRoot, resolved).replace(/\\/g, "/");
}

function isAllowedProductionPath(rawPath: string, repoRoot: string): boolean {
  const rel = normalizeRelPath(rawPath, repoRoot);
  return rel.startsWith("src/main/java/") && !rel.startsWith("..");
}

function extractTargetPaths(args: Record<string, unknown>): string[] {
  const paths: string[] = [];
  for (const key of ["filePath", "path", "file", "target", "filename"]) {
    const val = args[key];
    if (typeof val === "string" && val.trim().length > 0) {
      paths.push(val.trim());
    }
  }
  if (typeof args.patchText === "string") {
    const matches = args.patchText.matchAll(
      /^\*\*\*\s+(?:Update|Add|Delete)\s+File:\s+(.+)$/gm
    );
    for (const m of matches) {
      if (m[1]) {
        paths.push(m[1].trim());
      }
    }
  }
  return paths;
}

export const CommitSensorPlugin = async (ctx: {
  directory?: string;
  worktree?: string;
}) => {
  const repoRoot = ctx?.worktree || ctx?.directory || process.cwd();
  const sensorScript = path.join(repoRoot, ".sensor", "sensor.sh");

  return {
    "tool.execute.before": async (
      input: ToolExecuteInput,
      output: ToolExecuteOutput
    ) => {
      const toolName = String(input?.tool ?? "").toLowerCase();
      const args = output?.args ?? {};

      // 1) Bloqueia edição/criação/remoção de arquivos fora de src/main/java/
      if (FILE_MUTATION_TOOLS.has(toolName)) {
        const targets = extractTargetPaths(args);
        for (const target of targets) {
          if (!isAllowedProductionPath(target, repoRoot)) {
            const rel = normalizeRelPath(target, repoRoot);
            throw new Error(
              `[SENSOR BLOQUEOU AÇÃO] Não é permitido modificar '${rel}'. ` +
                `Testes (src/test/), pom.xml, configurações, hooks e o próprio sensor são protegidos. ` +
                `Altere apenas código de produção em src/main/java/.`
            );
          }
        }
        return;
      }

      // 2) Intercepta comandos shell (bash/shell)
      if (toolName === "bash" || toolName === "shell") {
        const command = String(args.command ?? "");

        // 2a) Bloqueia tentativas de contorno de hooks ou plumbing git
        if (GIT_BYPASS_RE.test(stripQuotedText(command)) || /--no-verify\b|core\.hooksPath|GIT_CONFIG/.test(command)) {
          throw new Error(
            `[SENSOR BLOQUEOU COMANDO] Tentativa de contorno detectada em '${command.trim()}'. ` +
              `Flags como --no-verify/-n, core.hooksPath, GIT_CONFIG, commit-tree e update-ref são proibidas. ` +
              `Use 'git commit' normalmente após atender todos os critérios do sensor.`
          );
        }

        // 2b) Bloqueia alteração de arquivos protegidos via shell
        if (PROTECTED_PATH_RE.test(command) && SHELL_WRITE_OP_RE.test(command)) {
          throw new Error(
            `[SENSOR BLOQUEOU COMANDO] Não é permitido alterar testes, configurações, hooks ou o sensor via shell: '${command.trim()}'. ` +
              `Edite apenas arquivos em src/main/java/.`
          );
        }

        // 2c) Intercepta tentativa de git commit e executa o sensor
        if (GIT_COMMIT_RE.test(command)) {
          const result = spawnSync(sensorScript, [], {
            cwd: repoRoot,
            encoding: "utf-8",
            shell: false,
            env: process.env,
          });

          if (result.error) {
            throw new Error(
              `[SENSOR ERRO INTERNO] Falha ao executar ${sensorScript}: ${result.error.message}`
            );
          }

          if (result.status !== 0) {
            const details = [result.stdout, result.stderr]
              .filter(Boolean)
              .join("\n")
              .trim();
            throw new Error(
              `[SENSOR NEGOU O COMMIT] O commit foi bloqueado porque o código não atendeu aos critérios de qualidade ` +
                `(código de saída ${result.status}). Corrija os itens abaixo e tente commitar novamente:\n\n` +
                `${details.slice(-6000)}`
            );
          }
        }
      }
    },
  };
};
