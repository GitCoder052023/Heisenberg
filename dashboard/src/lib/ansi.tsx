import type { ReactNode } from 'react';

/**
 * hb colours its output (green ==>, yellow warnings, red errors, dim hints).
 * Keeping those colours keeps the output reading the way it does in a terminal.
 */
const COLORS: Record<string, string> = {
  '31': 'text-red-400',
  '32': 'text-emerald-400',
  '33': 'text-amber-300',
  '34': 'text-sky-400',
  '35': 'text-fuchsia-400',
  '36': 'text-cyan-400',
  '90': 'text-gray-500',
  '91': 'text-red-400',
  '92': 'text-emerald-400',
  '93': 'text-amber-300',
  '94': 'text-sky-400',
  '95': 'text-fuchsia-400',
  '96': 'text-cyan-400',
};

export function Ansi({ text }: { text: string }): ReactNode {
  if (!text.includes('\x1b[')) return text;
  const parts: ReactNode[] = [];
  let cls: string[] = [];
  let last = 0;
  // eslint-disable-next-line no-control-regex -- matching ANSI escapes is the point
  const re = /\x1b\[([0-9;]*)m/g;
  let m: RegExpExecArray | null;
  let key = 0;
  while ((m = re.exec(text))) {
    if (m.index > last) parts.push(<span key={key++} className={cls.join(' ')}>{text.slice(last, m.index)}</span>);
    for (const code of (m[1] || '0').split(';')) {
      if (code === '0' || code === '') cls = [];
      else if (code === '1') cls.push('font-semibold');
      else if (code === '2') cls.push('opacity-60');
      else if (COLORS[code]) cls.push(COLORS[code]);
    }
    last = re.lastIndex;
  }
  if (last < text.length) parts.push(<span key={key++} className={cls.join(' ')}>{text.slice(last)}</span>);
  return parts;
}

// eslint-disable-next-line no-control-regex -- matching ANSI escapes is the point
export const stripAnsi = (s: string) => s.replace(/\x1b\[[0-9;]*[A-Za-z]/g, '');
