import type { Failure } from './types.ts';
import { stripAnsi } from './exec.ts';

/**
 * Pulls what actually broke out of a job log, so a red job says "this test,
 * this assertion" at the top instead of leaving it two thousand lines down.
 *
 * Recognises the common shapes: node:test (TAP), vitest and jest, tsc, eslint,
 * and the host guard's refusals (ci-runner/hooks/job-started.sh). Anything
 * else GitHub flagged with ##[error] is kept as a fallback, so nothing red is
 * ever hidden.
 */

const TS_PREFIX = /^﻿?\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z ?/;

export function cleanLine(line: string): string {
  return stripAnsi(line.replace(TS_PREFIX, '')).replace(/\r$/, '');
}

export function extractFailures(rawLines: string[]): Failure[] {
  const lines = rawLines.map(cleanLine);
  const tests: (Failure & { suite: boolean; depth: number })[] = [];
  const out: Failure[] = [];

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];

    // node:test (TAP). Indentation is nesting; the YAML block that follows
    // says whether it is a suite and carries the assertion.
    const tap = /^(\s*)not ok \d+ - (.+?)(\s+#.*)?$/.exec(line);
    if (tap) {
      const depth = tap[1].length;
      let suite = false;
      let location: string | null = null;
      const detail: string[] = [];
      let inError = false;
      for (let j = i + 1; j < Math.min(lines.length, i + 80); j++) {
        const l = lines[j];
        const trimmed = l.trim();
        if (/^(\s*)(not )?ok \d+ - /.test(l) || /^\s*# Subtest:/.test(l)) break;
        if (trimmed === '...') break;
        if (trimmed.startsWith("type: 'suite'")) suite = true;
        const loc = /^location: '(.+)'$/.exec(trimmed);
        if (loc) location = loc[1].replace(/^.*\/_work\/[^/]+\/[^/]+\//, '');
        if (/^error: [|>]-?$/.test(trimmed)) { inError = true; continue; }
        const inline = /^error: (?![|>])(.+)$/.exec(trimmed);
        if (inline) { detail.push(inline[1].replace(/^'|'$/g, '')); continue; }
        if (inError) {
          if (/^(code|stack|failureType|expected|actual|operator|name|cause):/.test(trimmed)) { inError = false; continue; }
          if (detail.length < 8 && trimmed) detail.push(trimmed);
        }
      }
      tests.push({ kind: 'test', title: tap[2], detail, location, line: i, suite, depth });
      continue;
    }

    // vitest / jest
    const vt = /^\s*(?:FAIL|×|✗)\s+(.+?)(?:\s+\d+ms)?$/.exec(line);
    if (vt && !/^\s*FAIL\s*$/.test(line)) {
      const detail: string[] = [];
      for (let j = i + 1; j < Math.min(lines.length, i + 12); j++) {
        const t = lines[j].trim();
        if (/^(AssertionError|Error|TypeError|expected|Expected|Received|→)/.test(t)) detail.push(t);
        if (detail.length >= 4) break;
      }
      out.push({ kind: 'test', title: vt[1], detail, location: null, line: i });
      continue;
    }

    // tsc
    const tsc = /^(.+?\.(?:tsx?|mts|cts))\((\d+),(\d+)\): error (TS\d+): (.+)$/.exec(line) || /^(.+?\.(?:tsx?|mts|cts)):(\d+):(\d+) - error (TS\d+): (.+)$/.exec(line);
    if (tsc) {
      out.push({ kind: 'typecheck', title: `${tsc[4]}: ${tsc[5]}`, detail: [], location: `${tsc[1]}:${tsc[2]}:${tsc[3]}`, line: i });
      continue;
    }

    // eslint stylish: a file path line, then "  12:5  error  message  rule"
    const lint = /^\s+(\d+):(\d+)\s+error\s+(.+?)\s{2,}(\S+)$/.exec(line);
    if (lint) {
      let file: string | null = null;
      for (let j = i - 1; j >= Math.max(0, i - 200); j--) {
        if (/^\/?\S+\.(?:[cm]?[jt]sx?)$/.test(lines[j].trim())) { file = lines[j].trim(); break; }
      }
      out.push({ kind: 'lint', title: `${lint[3]} (${lint[4]})`, detail: [], location: file ? `${file}:${lint[1]}:${lint[2]}` : null, line: i });
      continue;
    }

    // The host guard refuses with ::error::host guard: <why>
    const guard = /(?:##\[error\]|::error::)host guard: (.+)$/.exec(line);
    if (guard) {
      out.push({ kind: 'guard', title: `Host guard refused the job: ${guard[1]}`, detail: [], location: null, line: i });
      continue;
    }

    const ghError = /^##\[error\](.+)$/.exec(line);
    if (ghError) out.push({ kind: 'error', title: ghError[1], detail: [], location: null, line: i });
  }

  // Report the tests that failed, not every suite above them: a suite fails
  // because its test did, and listing both buries the one that matters.
  const leafTests = tests.filter((t) => !t.suite || !tests.some((o) => o !== t && !o.suite && o.line > t.line - 400 && o.line < t.line && o.depth > t.depth));
  const result: Failure[] = [...leafTests.map(({ suite: _s, depth: _d, ...f }) => f), ...out];

  // "Process completed with exit code 1" adds nothing once the cause is known.
  const specific = result.filter((f) => f.kind !== 'error');
  const generic = result.filter((f) => f.kind === 'error' && !(result.length > 1 && /Process completed with exit code/.test(f.title)));
  return [...specific, ...generic].sort((a, b) => a.line - b.line).slice(0, 50);
}

/** GitHub's ##[group] markers, kept so the UI can fold setup noise away. */
export function prepareLogLines(raw: string): string[] {
  return raw.split('\n').map((l) => l.replace(TS_PREFIX, '').replace(/\r$/, ''));
}
