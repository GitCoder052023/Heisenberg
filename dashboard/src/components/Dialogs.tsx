import { useState, type ReactNode } from 'react';
import { usePoll, errorText } from '../lib/api.ts';
import { gateName, imageRef, short } from '../lib/format.ts';
import type { ProductionState } from '../lib/types.ts';
import { useActions } from './Actions.tsx';
import { useOverview } from './Layout.tsx';
import { Button, Check, Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle, ErrorNote, Input } from './ui.tsx';

function useSubmit(onClose: () => void) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const submit = async (fn: () => Promise<void>) => {
    setBusy(true);
    setError(null);
    try {
      await fn();
      onClose();
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };
  return { busy, error, submit };
}

function TypeToConfirm({ phrase, what, value, onChange, onEnter }: { phrase: string; what: string; value: string; onChange: (v: string) => void; onEnter: () => void }) {
  return (
    <label className="grid gap-1.5 text-sm">
      <span className="text-gray-600">
        Type <code className="mono rounded bg-gray-100 px-1.5 py-0.5 text-gray-900">{phrase}</code> {what}
      </span>
      <Input
        value={value}
        onChange={(e) => onChange(e.target.value)}
        onKeyDown={(e) => e.key === 'Enter' && onEnter()}
        className="mono"
        autoComplete="off"
        spellCheck={false}
      />
    </label>
  );
}

/** hb deploy <sha>: every gate applies, the CI gate included. */
export function DeploySheet({ initialSha = '', checkNote, onClose }: { initialSha?: string; checkNote?: ReactNode; onClose: () => void }) {
  const { start } = useActions();
  const overview = useOverview();
  const [sha, setSha] = useState(initialSha);
  const [force, setForce] = useState(false);
  const [typed, setTyped] = useState('');
  const { busy, error, submit } = useSubmit(onClose);
  const valid = /^[0-9a-f]{7,40}$/.test(sha.trim());
  const phrase = sha.trim().slice(0, 7);
  const armed = valid && typed.trim() === phrase && !busy;
  const go = () => armed && void submit(() => start('deploy', { sha: sha.trim(), force }));

  return (
    <Dialog open onOpenChange={(o) => !o && !busy && onClose()}>
      <DialogContent className="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>Deploy a commit</DialogTitle>
          <DialogDescription>
            Runs <code className="mono">hb deploy &lt;sha&gt;</code>.{' '}
            {overview?.ciCheck ? `The CI gate still applies: a commit whose ${gateName(overview.ciCheck)} has not passed is refused. ` : ''}The release is
            started as the idle colour and proved there (health, warm-up) before the cutover, then smoke-tested and soaked, and reverted automatically if any of
            that fails.
          </DialogDescription>
        </DialogHeader>
        {!initialSha && (
          <label className="grid gap-1.5 text-sm">
            <span className="text-gray-600">Commit SHA</span>
            <Input
              autoFocus
              value={sha}
              onChange={(e) => setSha(e.target.value.trim().toLowerCase())}
              className="mono"
              placeholder="e.g. 8065012e44d8"
              autoComplete="off"
              spellCheck={false}
            />
          </label>
        )}
        {initialSha && (
          <div className="mono rounded-lg border border-gray-200 px-3 py-2 text-sm">
            {initialSha}
            {checkNote && <div className="mt-1 font-sans text-xs text-gray-500">{checkNote}</div>}
          </div>
        )}
        <Check checked={force} onChange={setForce}>
          <code className="mono">--force</code>{' '}
          <span className="text-gray-500">
            a deliberate retry: deploy it even if it is already live, or was marked failed by an earlier deploy or a rollback (the marker is cleared). It does not
            skip any gate.
          </span>
        </Check>
        {valid && <TypeToConfirm phrase={phrase} what="to deploy it to production" value={typed} onChange={setTyped} onEnter={go} />}
        {error && <ErrorNote>{error}</ErrorNote>}
        <DialogFooter>
          <Button variant="outline" size="sm" onClick={onClose} disabled={busy}>
            Cancel
          </Button>
          <Button size="sm" disabled={!armed} onClick={go}>
            {busy ? 'Starting…' : `Deploy ${phrase}`}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}

/** hb rollback [tag]: production goes back to an image already on disk. */
export function RollbackSheet({ initialTag, onClose }: { initialTag?: string; onClose: () => void }) {
  const { start } = useActions();
  const imageName = useOverview()?.imageName;
  const { data: prod } = usePoll<ProductionState>('/production', 0);
  const [tag, setTag] = useState(initialTag ?? '');
  const [typed, setTyped] = useState('');
  const { busy, error, submit } = useSubmit(onClose);
  const target = tag || prod?.previousTag || '';
  const options = (prod?.images ?? []).filter((i) => i.tag !== prod?.currentTag);
  const known = !tag || options.some((i) => i.tag === tag);
  const armed = !!target && typed.trim() === target && !busy;
  const go = () => armed && void submit(() => start('rollback', tag ? { tag } : {}));

  return (
    <Dialog open onOpenChange={(o) => !o && !busy && onClose()}>
      <DialogContent className="sm:max-w-xl">
        <DialogHeader>
          <DialogTitle>Roll back production</DialogTitle>
          <DialogDescription>
            Runs <code className="mono">hb rollback{tag ? ` ${tag}` : ''}</code>. It starts an image that is already on this Mac beside the live one (no build, no
            CI), checks it answers ready, moves the gateway onto it and stops the other copy. The release it leaves is marked failed so the watcher does not put
            it straight back. Afterwards, fix forward with a new commit.
          </DialogDescription>
        </DialogHeader>
        <div className="grid gap-1.5 text-sm">
          <span className="text-gray-600">Roll back to</span>
          <select className="mono h-10 rounded-lg border border-gray-300 bg-white px-3 outline-none focus-visible:ring-3 focus-visible:ring-gray-900/10" value={tag} onChange={(e) => {
            setTag(e.target.value);
            setTyped('');
          }}>
            <option value="">previous release ({prod?.previousTag || 'none recorded'})</option>
            {!known && <option value={tag}>{tag}</option>}
            {options.map((i) => (
              <option key={i.tag} value={i.tag}>
                {imageRef(imageName, i.tag)} — built {i.created}
                {i.tag === prod?.lastGoodTag ? ' (last good)' : ''}
              </option>
            ))}
          </select>
          {prod && (
            <span className="text-xs text-gray-500">
              Live now: <span className="mono">{prod.currentTag ? imageRef(imageName, prod.currentTag) : '—'}</span> on {prod.activeColor}
            </span>
          )}
          {prod && !known && <span className="text-xs text-amber-700">{tag} is not among the images on this Mac; hb rollback will refuse it.</span>}
        </div>
        {target && <TypeToConfirm phrase={target} what="to roll production back to it" value={typed} onChange={setTyped} onEnter={go} />}
        {error && <ErrorNote>{error}</ErrorNote>}
        <DialogFooter>
          <Button variant="outline" size="sm" onClick={onClose} disabled={busy}>
            Cancel
          </Button>
          <Button variant="destructive" size="sm" disabled={!armed} onClick={go}>
            {busy ? 'Starting…' : `Roll back to ${short(target) || '…'}`}
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
