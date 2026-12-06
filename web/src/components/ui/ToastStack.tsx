import { AlertCircle, AlertTriangle, CheckCircle2, Info, X } from "lucide-react";

export type ToastTone = "ok" | "warn" | "error" | "info";

export interface ToastItem {
  id: string;
  tone: ToastTone;
  title: string;
  detail?: string;
}

export function ToastStack({
  toasts,
  onDismiss,
}: {
  toasts: ToastItem[];
  onDismiss: (id: string) => void;
}) {
  if (toasts.length === 0) return null;

  return (
    <div className="fixed bottom-14 right-5 z-50 flex flex-col gap-2 w-96 max-w-[calc(100vw-2rem)] pointer-events-none">
      {toasts.map((t) => {
        const Icon =
          t.tone === "ok"
            ? CheckCircle2
            : t.tone === "warn"
              ? AlertTriangle
              : t.tone === "error"
                ? AlertCircle
                : Info;
        const accentColor =
          t.tone === "ok"
            ? "var(--status-ok)"
            : t.tone === "warn"
              ? "var(--status-warn)"
              : t.tone === "error"
                ? "var(--status-danger)"
                : "var(--accent-primary)";
        return (
          <div
            key={t.id}
            data-toast-tone={t.tone}
            role={t.tone === "error" || t.tone === "warn" ? "alert" : "status"}
            className="pointer-events-auto surface-card rounded-lg p-3 flex items-start gap-2.5 animate-panel-reveal"
            style={{ borderLeft: `3px solid ${accentColor}` }}
          >
            <Icon className="w-4 h-4 shrink-0 mt-0.5" style={{ color: accentColor }} />
            <div className="min-w-0 flex-1">
              <div className="text-xs font-semibold text-[var(--text-primary)]">{t.title}</div>
              {t.detail && (
                <div className="text-[11px] text-[var(--text-muted)] mt-0.5 break-all whitespace-pre-line line-clamp-4">
                  {t.detail}
                </div>
              )}
            </div>
            <button
              type="button"
              onClick={() => onDismiss(t.id)}
              className="text-[var(--text-muted)] hover:text-[var(--text-primary)] cursor-pointer"
              aria-label="关闭提示"
            >
              <X className="w-3.5 h-3.5" />
            </button>
          </div>
        );
      })}
    </div>
  );
}
