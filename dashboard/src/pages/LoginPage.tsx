import { Hexagon, KeyRound } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import { Button, ErrorNote, Input } from '../components/ui.tsx';
import { api, errorText } from '../lib/api.ts';
import type { SessionState } from '../lib/types.ts';

/**
 * One sign-in per browser, then an HttpOnly session cookie. The code in the
 * link `hb dash login` opens works once and only briefly, so it is harmless in
 * the browser's history; pasting the token works too.
 */
export function LoginPage() {
  const [params] = useSearchParams();
  const navigate = useNavigate();
  const [token, setToken] = useState('');
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [app, setApp] = useState('');
  const tried = useRef(false);
  const code = params.get('code');

  useEffect(() => {
    api<SessionState>('/session').then(
      (s) => {
        setApp(s.app);
        if (s.authenticated && !code) navigate('/', { replace: true });
      },
      () => {}
    );
  }, [code, navigate]);

  useEffect(() => {
    document.title = app ? `hb · ${app}` : 'hb';
  }, [app]);

  const signIn = async (body: { token: string } | { code: string }) => {
    setBusy(true);
    setError(null);
    try {
      await api('/session', { method: 'POST', body });
      navigate('/', { replace: true });
    } catch (err) {
      setError(errorText(err));
      // Drop a spent code from the address bar.
      navigate('/login', { replace: true });
    } finally {
      setBusy(false);
    }
  };

  useEffect(() => {
    if (code && !tried.current) {
      tried.current = true;
      void signIn({ code });
    }
  });

  return (
    <div className="flex min-h-screen items-center justify-center px-6">
      <div className="w-full max-w-sm">
        <div className="mb-8 flex items-center gap-2">
          <span className="flex size-8 items-center justify-center rounded-md bg-gray-900 text-white">
            <Hexagon className="size-4" strokeWidth={2.4} />
          </span>
          <span className="text-lg font-semibold tracking-tight">Heisenberg</span>
          {app && (
            <>
              <span className="text-gray-300">/</span>
              <span className="truncate text-lg text-gray-600">{app}</span>
            </>
          )}
        </div>
        <form
          className="space-y-4 rounded-xl border border-gray-200 bg-white p-6"
          onSubmit={(e) => {
            e.preventDefault();
            if (token.trim()) void signIn({ token: token.trim() });
          }}
        >
          <div>
            <h1 className="font-semibold">Sign in</h1>
            <p className="mt-1 text-sm leading-relaxed text-gray-500">
              From a terminal on this Mac, <code className="mono rounded bg-gray-100 px-1 text-gray-800">hb dash login</code> opens this page signed in. Or paste
              the dashboard token: <code className="mono rounded bg-gray-100 px-1 text-gray-800">hb dash token</code> says where it is kept.
            </p>
          </div>
          <label className="relative block">
            <span className="sr-only">Dashboard token</span>
            <KeyRound className="pointer-events-none absolute left-3 top-1/2 size-4 -translate-y-1/2 text-gray-400" />
            <Input
              type="password"
              autoFocus
              autoComplete="off"
              value={token}
              onChange={(e) => setToken(e.target.value)}
              placeholder="Dashboard token"
              className="mono pl-9"
            />
          </label>
          {code && busy && <p className="text-sm text-gray-500">Signing in with the code…</p>}
          {error && <ErrorNote>{error}</ErrorNote>}
          <Button type="submit" className="w-full" disabled={!token.trim() || busy}>
            Sign in
          </Button>
        </form>
      </div>
    </div>
  );
}
