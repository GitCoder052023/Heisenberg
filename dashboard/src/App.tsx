import { useEffect, useState, type ReactNode } from 'react';
import { Navigate, Route, Routes, useLocation, useNavigate } from 'react-router-dom';
import { ActionsProvider } from './components/Actions.tsx';
import { Layout } from './components/Layout.tsx';
import { api, UNAUTHORIZED } from './lib/api.ts';
import type { SessionState } from './lib/types.ts';
import { ActivityPage } from './pages/ActivityPage.tsx';
import { DeploymentPage } from './pages/DeploymentPage.tsx';
import { DeploymentsPage } from './pages/DeploymentsPage.tsx';
import { LoginPage } from './pages/LoginPage.tsx';
import { ProductionPage } from './pages/ProductionPage.tsx';
import { RunnersPage } from './pages/RunnersPage.tsx';

/** Sends a browser without a session to /login before any page asks the API for data. */
function RequireSession({ children }: { children: ReactNode }) {
  const location = useLocation();
  const [state, setState] = useState<'checking' | 'in' | 'out'>('checking');
  useEffect(() => {
    api<SessionState>('/session').then(
      (s) => setState(s.authenticated ? 'in' : 'out'),
      () => setState('out')
    );
  }, [location.key]);
  if (state === 'checking') return null;
  if (state === 'out') return <Navigate to="/login" replace />;
  return children;
}

/** A session that expires while a page is open: any 401 goes back to sign-in. */
function SignOutOnUnauthorized() {
  const navigate = useNavigate();
  useEffect(() => {
    const onUnauthorized = () => {
      if (window.location.pathname !== '/login') navigate('/login', { replace: true });
    };
    window.addEventListener(UNAUTHORIZED, onUnauthorized);
    return () => window.removeEventListener(UNAUTHORIZED, onUnauthorized);
  }, [navigate]);
  return null;
}

export function App() {
  return (
    <ActionsProvider>
      <SignOutOnUnauthorized />
      <Routes>
        <Route path="login" element={<LoginPage />} />
        <Route
          element={
            <RequireSession>
              <Layout />
            </RequireSession>
          }
        >
          <Route index element={<DeploymentsPage />} />
          <Route path="deployments/:sha" element={<DeploymentPage />} />
          <Route path="production" element={<ProductionPage />} />
          <Route path="runners" element={<RunnersPage />} />
          <Route path="activity" element={<ActivityPage />} />
          <Route path="activity/:id" element={<ActivityPage />} />
          <Route path="*" element={<Navigate to="/" replace />} />
        </Route>
      </Routes>
    </ActionsProvider>
  );
}
