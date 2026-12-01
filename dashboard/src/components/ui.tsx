import { X } from 'lucide-react';
import {
  createContext,
  useContext,
  useEffect,
  useId,
  useRef,
  useState,
  type ButtonHTMLAttributes,
  type HTMLAttributes,
  type InputHTMLAttributes,
  type ReactNode,
} from 'react';
import { createPortal } from 'react-dom';

/**
 * The few primitives the dashboard needs, kept local so it has no UI library
 * to keep up with: a button, an input and an accessible modal dialog.
 */

const cx = (...c: (string | false | null | undefined)[]) => c.filter(Boolean).join(' ');

type Variant = 'dark' | 'outline' | 'ghost' | 'destructive';
type Size = 'default' | 'sm' | 'xs' | 'icon-sm';

const VARIANTS: Record<Variant, string> = {
  dark: 'bg-gray-900 text-white border border-gray-900 hover:bg-gray-800 shadow-sm',
  outline: 'border border-gray-300 bg-white text-gray-900 hover:bg-gray-50 hover:border-gray-400 shadow-xs',
  ghost: 'text-gray-600 hover:bg-gray-100 hover:text-gray-900',
  destructive: 'border border-red-200 bg-red-50 text-red-700 hover:bg-red-100 hover:border-red-300 focus-visible:ring-red-500/25',
};

const SIZES: Record<Size, string> = {
  default: 'h-10 gap-2 px-4 text-sm [&_svg:not([class*=size-])]:size-4',
  sm: 'h-8 gap-1.5 px-3 text-[13px] [&_svg:not([class*=size-])]:size-3.5',
  xs: 'h-7 gap-1.5 px-2.5 text-xs [&_svg:not([class*=size-])]:size-3',
  'icon-sm': 'size-8 [&_svg:not([class*=size-])]:size-4',
};

export function Button({
  variant = 'dark',
  size = 'default',
  className,
  type = 'button',
  ...props
}: ButtonHTMLAttributes<HTMLButtonElement> & { variant?: Variant; size?: Size }) {
  return (
    <button
      type={type}
      className={cx(
        'inline-flex shrink-0 cursor-pointer select-none items-center justify-center whitespace-nowrap rounded-lg font-medium transition-colors',
        'outline-none focus-visible:ring-3 focus-visible:ring-gray-900/20 disabled:pointer-events-none disabled:opacity-45',
        '[&_svg]:pointer-events-none [&_svg]:shrink-0',
        VARIANTS[variant],
        SIZES[size],
        className
      )}
      {...props}
    />
  );
}

export function Input({ className, ...props }: InputHTMLAttributes<HTMLInputElement>) {
  return (
    <input
      className={cx(
        'h-10 w-full min-w-0 rounded-lg border border-gray-300 bg-white px-3 text-sm text-gray-900 outline-none transition-shadow',
        'placeholder:text-gray-400 focus-visible:border-gray-500 focus-visible:ring-3 focus-visible:ring-gray-900/10',
        'disabled:cursor-not-allowed disabled:bg-gray-50 disabled:text-gray-500',
        className
      )}
      {...props}
    />
  );
}

const FOCUSABLE = 'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])';

const DialogIds = createContext<{ title: string; description: string; close: () => void } | null>(null);
const DialogOpen = createContext<{ onOpenChange: (open: boolean) => void } | null>(null);

/** Controlled: render it with `open` and close it from `onOpenChange(false)`. */
export function Dialog({ open, onOpenChange, children }: { open: boolean; onOpenChange: (open: boolean) => void; children: ReactNode }) {
  if (!open) return null;
  return <DialogOpen.Provider value={{ onOpenChange }}>{children}</DialogOpen.Provider>;
}

/**
 * role=dialog with aria-modal, labelled by its title and described by its
 * description. Focus moves in on open (to an autofocus field if there is one),
 * Tab stays inside, Escape and a click outside close it, and focus goes back
 * to whatever had it before.
 */
export function DialogContent({ className, children }: { className?: string; children: ReactNode }) {
  const ctx = useContext(DialogOpen);
  const ref = useRef<HTMLDivElement>(null);
  const id = useId();
  const close = () => ctx?.onOpenChange(false);
  const closeRef = useRef(close);
  useEffect(() => {
    closeRef.current = close;
  });
  // Read during the first render, before an autoFocus field inside takes focus.
  const [previous] = useState(() => document.activeElement as HTMLElement | null);

  useEffect(() => {
    const el = ref.current;
    if (el && !el.contains(document.activeElement)) {
      const first = el.querySelector<HTMLElement>('[data-autofocus]') ?? el.querySelector<HTMLElement>(FOCUSABLE);
      (first ?? el).focus();
    }
    const { overflow } = document.body.style;
    document.body.style.overflow = 'hidden';

    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        closeRef.current();
        return;
      }
      if (e.key !== 'Tab' || !el) return;
      const items = [...el.querySelectorAll<HTMLElement>(FOCUSABLE)].filter((n) => n.offsetParent !== null);
      if (!items.length) {
        e.preventDefault();
        return;
      }
      const head = items[0];
      const tail = items[items.length - 1];
      if (e.shiftKey && document.activeElement === head) {
        e.preventDefault();
        tail.focus();
      } else if (!e.shiftKey && document.activeElement === tail) {
        e.preventDefault();
        head.focus();
      }
    };
    document.addEventListener('keydown', onKey, true);
    return () => {
      document.removeEventListener('keydown', onKey, true);
      document.body.style.overflow = overflow;
      if (previous && document.contains(previous)) previous.focus();
    };
  }, [previous]);

  return createPortal(
    <DialogIds.Provider value={{ title: `${id}-title`, description: `${id}-description`, close }}>
      <div className="fixed inset-0 z-50 bg-gray-950/40 backdrop-blur-[2px]" aria-hidden onMouseDown={close} />
      <div
        ref={ref}
        role="dialog"
        aria-modal="true"
        aria-labelledby={`${id}-title`}
        aria-describedby={`${id}-description`}
        tabIndex={-1}
        className={cx(
          'dialog-in fixed left-1/2 top-1/2 z-50 grid max-h-[calc(100dvh-2rem)] w-full max-w-[calc(100%-2rem)] -translate-x-1/2 -translate-y-1/2 gap-4 overflow-y-auto',
          'rounded-xl border border-gray-200 bg-white p-6 text-sm text-gray-900 shadow-xl outline-none sm:max-w-lg',
          className
        )}
      >
        {children}
        <button
          type="button"
          onClick={close}
          aria-label="Close"
          className="absolute right-4 top-4 rounded-md p-1.5 text-gray-400 outline-none hover:bg-gray-100 hover:text-gray-700 focus-visible:ring-3 focus-visible:ring-gray-900/20"
        >
          <X className="size-4" />
        </button>
      </div>
    </DialogIds.Provider>,
    document.body
  );
}

export function DialogHeader({ className, ...props }: HTMLAttributes<HTMLDivElement>) {
  return <div className={cx('flex flex-col gap-1.5 pr-8', className)} {...props} />;
}

export function DialogTitle({ className, ...props }: HTMLAttributes<HTMLHeadingElement>) {
  const ids = useContext(DialogIds);
  return <h2 id={ids?.title} className={cx('text-base font-semibold leading-tight tracking-[-0.01em]', className)} {...props} />;
}

export function DialogDescription({ className, ...props }: HTMLAttributes<HTMLDivElement>) {
  const ids = useContext(DialogIds);
  return <div id={ids?.description} className={cx('text-[13px] leading-relaxed text-gray-600', className)} {...props} />;
}

export function DialogFooter({ className, ...props }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div
      className={cx('-mx-6 -mb-6 mt-2 flex flex-col-reverse gap-2 rounded-b-xl border-t border-gray-100 bg-gray-50 px-6 py-4 sm:flex-row sm:justify-end', className)}
      {...props}
    />
  );
}

/** A checkbox with its explanation beside it. */
export function Check({ checked, onChange, children }: { checked: boolean; onChange: (v: boolean) => void; children: ReactNode }) {
  return (
    <label className="flex cursor-pointer items-start gap-2.5 text-sm">
      <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-gray-900" checked={checked} onChange={(e) => onChange(e.target.checked)} />
      <span>{children}</span>
    </label>
  );
}

export function ErrorNote({ children }: { children: ReactNode }) {
  return <p className="rounded-lg border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">{children}</p>;
}
