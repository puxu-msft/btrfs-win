import type { ButtonHTMLAttributes, ReactNode } from "react";
import { Loader2, X } from "lucide-react";
import { useEffect } from "react";
import { engineDisplayName } from "../../lib/format";

export type ButtonVariant = "primary" | "secondary" | "ghost" | "danger" | "warning";
export type ButtonSize = "xs" | "sm" | "md";

interface ButtonProps extends ButtonHTMLAttributes<HTMLButtonElement> {
  variant?: ButtonVariant;
  size?: ButtonSize;
  loading?: boolean;
  icon?: ReactNode;
}

export function Button({
  variant = "secondary",
  size = "md",
  loading = false,
  icon,
  children,
  className = "",
  disabled,
  type = "button",
  ...rest
}: ButtonProps) {
  const sizeCls =
    size === "xs"
      ? "px-2 py-1 text-xs gap-1 rounded"
      : size === "sm"
        ? "px-2.5 py-1.5 text-xs gap-1.5 rounded-md"
        : "px-3.5 py-2 text-sm gap-2 rounded-md";

  const variantCls =
    variant === "primary"
      ? "bg-[var(--accent-primary)] text-slate-950 dark:text-slate-950 font-semibold hover:bg-[var(--accent-primary-hover)] shadow-xs"
      : variant === "danger"
        ? "bg-[var(--status-danger)] text-white font-semibold hover:opacity-90"
        : variant === "warning"
          ? "bg-[var(--status-warn)] text-slate-950 font-semibold hover:opacity-90"
          : variant === "ghost"
            ? "bg-transparent text-[var(--text-secondary)] hover:bg-[var(--bg-hover)] hover:text-[var(--text-primary)]"
            : "bg-[var(--bg-elevated)] text-[var(--text-primary)] border border-[var(--border-subtle)] hover:border-[var(--border-strong)] hover:bg-[var(--bg-hover)]";

  return (
    <button
      type={type}
      disabled={disabled || loading}
      className={`inline-flex items-center justify-center whitespace-nowrap transition-colors duration-120 cursor-pointer disabled:opacity-45 disabled:cursor-not-allowed ${sizeCls} ${variantCls} ${className}`}
      {...rest}
    >
      {loading ? <Loader2 className="w-3.5 h-3.5 animate-spin shrink-0" /> : icon}
      {children}
    </button>
  );
}

export type BadgeTone = "neutral" | "accent" | "ok" | "warn" | "danger";

export function Badge({
  tone = "neutral",
  children,
  className = "",
  title,
}: {
  tone?: BadgeTone;
  children: ReactNode;
  className?: string;
  title?: string;
}) {
  const toneCls =
    tone === "accent"
      ? "bg-[var(--accent-soft)] text-[var(--accent-primary)] border-[var(--accent-primary)]/25"
      : tone === "ok"
        ? "bg-[var(--status-ok-soft)] text-[var(--status-ok)] border-[var(--status-ok)]/25"
        : tone === "warn"
          ? "bg-[var(--status-warn-soft)] text-[var(--status-warn)] border-[var(--status-warn)]/30"
          : tone === "danger"
            ? "bg-[var(--status-danger-soft)] text-[var(--status-danger)] border-[var(--status-danger)]/30"
            : "bg-[var(--bg-well)] text-[var(--text-secondary)] border-[var(--border-subtle)]";

  return (
    <span
      title={title}
      className={`inline-flex items-center gap-1 px-2 py-0.5 text-[11px] leading-tight font-medium rounded border ${toneCls} ${className}`}
    >
      {children}
    </span>
  );
}

export function EngineBadge({
  engine,
  available = true,
  compact = false,
}: {
  engine: string | undefined;
  available?: boolean;
  compact?: boolean;
}) {
  const colorVar =
    engine === "go"
      ? "var(--engine-go)"
      : engine === "csharp"
        ? "var(--engine-csharp)"
        : engine === "zig"
          ? "var(--engine-zig)"
          : "var(--text-muted)";

  return (
    <span
      className={`inline-flex items-center gap-1.5 rounded border border-[var(--border-subtle)] bg-[var(--bg-well)] font-mono-tech ${
        compact ? "px-1.5 py-0.5 text-[11px]" : "px-2 py-0.5 text-xs"
      } ${available ? "text-[var(--text-primary)]" : "opacity-50 text-[var(--text-muted)]"}`}
    >
      <span
        className="w-1.5 h-1.5 rounded-full shrink-0"
        style={{ backgroundColor: available ? colorVar : "var(--text-muted)" }}
      />
      <span>{engineDisplayName(engine)}</span>
    </span>
  );
}

export function CapacityBar({
  used,
  total,
  height = "h-2",
  accent = "auto",
}: {
  used: number;
  total: number;
  height?: string;
  accent?: "auto" | "data" | "meta" | "system";
}) {
  const pct = total > 0 ? Math.min(100, Math.max(0, (used / total) * 100)) : 0;
  let barColor = "var(--accent-primary)";
  if (accent === "auto") {
    if (pct >= 90) barColor = "var(--status-danger)";
    else if (pct >= 75) barColor = "var(--status-warn)";
  } else if (accent === "meta") {
    barColor = "var(--engine-csharp)";
  } else if (accent === "system") {
    barColor = "var(--status-ok)";
  }

  return (
    <div className={`w-full ${height} rounded-full bg-[var(--bg-well)] border border-[var(--border-subtle)] overflow-hidden`}>
      <div
        className="h-full rounded-full transition-all duration-300"
        style={{
          width: `${pct}%`,
          backgroundColor: barColor,
        }}
      />
    </div>
  );
}

export function SectionCard({
  title,
  subtitle,
  icon,
  actions,
  children,
  className = "",
  bodyClassName = "p-4",
}: {
  title: ReactNode;
  subtitle?: ReactNode;
  icon?: ReactNode;
  actions?: ReactNode;
  children: ReactNode;
  className?: string;
  bodyClassName?: string;
}) {
  return (
    <section className={`surface-card rounded-lg overflow-hidden ${className}`}>
      <header className="px-4 py-3 border-b border-[var(--border-subtle)] flex items-center justify-between gap-3 bg-[var(--bg-elevated)]/60">
        <div className="flex items-center gap-2.5 min-w-0">
          {icon && <span className="text-[var(--accent-primary)] shrink-0">{icon}</span>}
          <div className="min-w-0">
            <h2 className="text-sm font-semibold tracking-tight text-[var(--text-primary)] truncate">
              {title}
            </h2>
            {subtitle && (
              <p className="text-xs text-[var(--text-muted)] truncate mt-0.5">{subtitle}</p>
            )}
          </div>
        </div>
        {actions && <div className="flex items-center gap-2 shrink-0">{actions}</div>}
      </header>
      <div className={bodyClassName}>{children}</div>
    </section>
  );
}

export function Modal({
  open,
  onClose,
  title,
  subtitle,
  widthClass = "max-w-lg",
  children,
  footer,
}: {
  open: boolean;
  onClose: () => void;
  title: ReactNode;
  subtitle?: ReactNode;
  widthClass?: string;
  children: ReactNode;
  footer?: ReactNode;
}) {
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") onClose();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [open, onClose]);

  if (!open) return null;

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/60 backdrop-blur-[2px]"
      role="dialog"
      aria-modal="true"
      onMouseDown={(e) => {
        if (e.target === e.currentTarget) onClose();
      }}
    >
      <div
        className={`w-full ${widthClass} surface-card rounded-xl overflow-hidden animate-panel-reveal`}
        style={{ boxShadow: "var(--shadow-modal)" }}
      >
        <div className="px-5 py-3.5 border-b border-[var(--border-subtle)] flex items-start justify-between gap-4 bg-[var(--bg-elevated)]">
          <div>
            <h3 className="text-base font-semibold text-[var(--text-primary)]">{title}</h3>
            {subtitle && <p className="text-xs text-[var(--text-muted)] mt-0.5">{subtitle}</p>}
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label="关闭弹窗"
            className="p-1 rounded text-[var(--text-muted)] hover:text-[var(--text-primary)] hover:bg-[var(--bg-hover)] cursor-pointer"
          >
            <X className="w-4 h-4" />
          </button>
        </div>
        <div className="p-5 max-h-[75vh] overflow-y-auto">{children}</div>
        {footer && (
          <div className="px-5 py-3 border-t border-[var(--border-subtle)] bg-[var(--bg-elevated)]/70 flex items-center justify-end gap-2">
            {footer}
          </div>
        )}
      </div>
    </div>
  );
}

export function FieldLabel({
  label,
  hint,
  children,
}: {
  label: string;
  hint?: string;
  children: ReactNode;
}) {
  return (
    <label className="block space-y-1.5">
      <div className="flex items-baseline justify-between gap-2">
        <span className="text-xs font-medium text-[var(--text-secondary)]">{label}</span>
        {hint && <span className="text-[11px] text-[var(--text-muted)]">{hint}</span>}
      </div>
      {children}
    </label>
  );
}

export const inputBaseCls =
  "w-full rounded-md border border-[var(--border-subtle)] bg-[var(--bg-well)] px-3 py-1.5 text-sm text-[var(--text-primary)] placeholder:text-[var(--text-muted)] focus:outline-none focus:border-[var(--accent-primary)] focus:ring-1 focus:ring-[var(--accent-primary)]/40 transition-colors";
