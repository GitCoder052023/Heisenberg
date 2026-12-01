import type { ActionLine, ActionRecord, ActionType, DeployRecord } from '../../../lib/node/types.ts';

/** The wire format lives with hb's Node layer; the UI only reads it. */
export type * from '../../../lib/node/types.ts';

/** GET /api/action-types */
export interface ActionTypeInfo {
  type: ActionType;
  label: string;
  summary: string;
  changes: boolean;
  exclusive: boolean;
  interruptible: boolean;
}

/** GET /api/actions/:id */
export interface ActionDetail {
  action: ActionRecord;
  lines: ActionLine[];
  deploy: DeployRecord | null;
}

/** GET /api/session */
export interface SessionState {
  authenticated: boolean;
  app: string;
}
