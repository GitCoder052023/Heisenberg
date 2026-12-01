import { useCallback, useEffect, useRef, useState } from 'react';

/**
 * Everything goes to /api on this origin. The browser carries the HttpOnly
 * session cookie; nothing here ever holds the dashboard token.
 */
export class ApiError extends Error {
  readonly status: number;

  constructor(status: number, message: string) {
    super(message);
    this.status = status;
  }
}

/** Fired when the session is gone, so the app can show the sign-in page. */
export const UNAUTHORIZED = 'hb:unauthorized';

export async function api<T>(path: string, init?: { method?: string; body?: unknown }): Promise<T> {
  const res = await fetch(`/api${path}`, {
    method: init?.method ?? 'GET',
    credentials: 'same-origin',
    headers: init?.body !== undefined ? { 'content-type': 'application/json' } : undefined,
    body: init?.body !== undefined ? JSON.stringify(init.body) : undefined,
  });
  const text = await res.text();
  let data: unknown = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    throw new ApiError(res.status, text.slice(0, 200) || `HTTP ${res.status}`);
  }
  if (!res.ok) {
    if (res.status === 401 && path !== '/session') window.dispatchEvent(new Event(UNAUTHORIZED));
    throw new ApiError(res.status, (data as { error?: string } | null)?.error ?? `HTTP ${res.status}`);
  }
  return data as T;
}

export const errorText = (err: unknown) => (err instanceof Error ? err.message : String(err));

/**
 * Poll an endpoint. The interval may change with what is on screen (faster
 * while something is running); a failed poll keeps the last good data.
 */
export function usePoll<T>(path: string | null, intervalMs: number) {
  const [data, setData] = useState<T | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const pathRef = useRef(path);

  useEffect(() => {
    pathRef.current = path;
  }, [path]);

  const load = useCallback(async () => {
    const p = pathRef.current;
    if (!p) return;
    try {
      const d = await api<T>(p);
      if (pathRef.current === p) {
        setData(d);
        setError(null);
      }
    } catch (err) {
      if (pathRef.current === p) setError(errorText(err));
    } finally {
      if (pathRef.current === p) setLoading(false);
    }
  }, []);

  useEffect(() => {
    pathRef.current = path;
    setLoading(true);
    setData(null);
    setError(null);
    if (!path) return;
    void load();
  }, [path, load]);

  useEffect(() => {
    if (!path || intervalMs <= 0) return;
    const id = window.setInterval(() => {
      if (document.visibilityState === 'visible') void load();
    }, intervalMs);
    return () => window.clearInterval(id);
  }, [path, intervalMs, load]);

  return { data, error, loading, refresh: load };
}
