import { useEffect, useState } from "react";
import { AlertTriangle } from "lucide-react";
import { Button, Modal, inputBaseCls } from "./Primitives";

export interface ConfirmDialogProps {
  open: boolean;
  onClose: () => void;
  onConfirm: () => Promise<void> | void;
  title: string;
  description: string;
  details?: string[];
  confirmLabel?: string;
  danger?: boolean;
  requireText?: string;
  requireTextLabel?: string;
  extraCheckboxLabel?: string;
  onExtraCheckboxChange?: (checked: boolean) => void;
  extraCheckboxChecked?: boolean;
}

export function ConfirmDialog({
  open,
  onClose,
  onConfirm,
  title,
  description,
  details,
  confirmLabel = "确认执行",
  danger = true,
  requireText,
  requireTextLabel,
  extraCheckboxLabel,
  onExtraCheckboxChange,
  extraCheckboxChecked = false,
}: ConfirmDialogProps) {
  const [typed, setTyped] = useState("");
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    if (open) {
      setTyped("");
      setBusy(false);
    }
  }, [open]);

  const canConfirm = !requireText || typed.trim() === requireText.trim();

  async function handleConfirm() {
    if (!canConfirm || busy) return;
    setBusy(true);
    try {
      await onConfirm();
      onClose();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Modal
      open={open}
      onClose={busy ? () => {} : onClose}
      title={
        <span className="inline-flex items-center gap-2">
          <AlertTriangle
            className="w-4 h-4 shrink-0"
            style={{ color: danger ? "var(--status-danger)" : "var(--status-warn)" }}
          />
          {title}
        </span>
      }
      widthClass="max-w-md"
      footer={
        <>
          <Button variant="secondary" size="sm" onClick={onClose} disabled={busy}>
            取消
          </Button>
          <Button
            variant={danger ? "danger" : "warning"}
            size="sm"
            loading={busy}
            disabled={!canConfirm}
            onClick={handleConfirm}
          >
            {confirmLabel}
          </Button>
        </>
      }
    >
      <div className="space-y-3.5 text-sm text-[var(--text-secondary)]">
        <p className="leading-relaxed">{description}</p>
        {details && details.length > 0 && (
          <ul className="space-y-1 rounded-md surface-well p-3 text-xs font-mono-tech text-[var(--text-primary)]">
            {details.map((line, i) => (
              <li key={i} className="break-all">
                {line}
              </li>
            ))}
          </ul>
        )}
        {extraCheckboxLabel && onExtraCheckboxChange && (
          <label className="flex items-start gap-2.5 p-2.5 rounded-md border border-[var(--status-danger)]/35 bg-[var(--status-danger-soft)] cursor-pointer text-xs text-[var(--text-primary)]">
            <input
              type="checkbox"
              className="mt-0.5 accent-red-500"
              checked={extraCheckboxChecked}
              onChange={(e) => onExtraCheckboxChange(e.target.checked)}
            />
            <span>{extraCheckboxLabel}</span>
          </label>
        )}
        {requireText && (
          <div className="space-y-1.5 pt-1">
            <p className="text-xs text-[var(--text-secondary)]">
              {requireTextLabel ?? "高危确认：请输入下方标识以解锁操作"}：
              <code className="ml-1.5 px-1.5 py-0.5 rounded bg-[var(--status-danger-soft)] text-[var(--status-danger)] font-mono-tech font-semibold">
                {requireText}
              </code>
            </p>
            <input
              type="text"
              className={`${inputBaseCls} font-mono-tech`}
              placeholder={`输入 ${requireText}`}
              value={typed}
              onChange={(e) => setTyped(e.target.value)}
              autoFocus
            />
          </div>
        )}
      </div>
    </Modal>
  );
}
