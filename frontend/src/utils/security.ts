import type { Role } from "../app/lib/types";

export interface AuthUser {
  id: string;
  full_name: string;
  role: Role;
  is_super_admin: boolean;
}

export function isValidRole(value: unknown): value is Role {
  return value === "teacher" || value === "admin";
}

/**
 * Validates the shape of `/auth/me` before trusting it for client routing.
 * Rejects unexpected roles (e.g. "student") instead of falling through to
 * privileged admin views.
 */
export function normalizeAuthUser(raw: unknown): AuthUser | null {
  if (!raw || typeof raw !== "object") return null;
  const record = raw as Record<string, unknown>;
  if (typeof record.id !== "string" || !record.id.trim()) return null;
  if (typeof record.full_name !== "string") return null;
  if (!isValidRole(record.role)) return null;
  return {
    id: record.id,
    full_name: record.full_name,
    role: record.role,
    is_super_admin: record.is_super_admin === true,
  };
}

export function isValidPassword(password: string): boolean {
  return password.length >= 6 && password.length <= 128;
}

/**
 * Safely converts Axios / FastAPI error responses (including 422 Pydantic
 * validation arrays) into plain text so React never crashes trying to render
 * raw error objects as JSX children.
 */
export function extractErrorMessage(
  err: unknown,
  fallback = "An unexpected error occurred.",
): string {
  if (!err || typeof err !== "object") return fallback;
  const response = (err as { response?: { data?: unknown } }).response;
  const data = response?.data;
  if (!data || typeof data !== "object") return fallback;

  const detail = (data as { detail?: unknown }).detail;
  if (typeof detail === "string" && detail.trim()) {
    return detail.trim().slice(0, 300);
  }
  if (Array.isArray(detail)) {
    const parts = detail
      .map((item) => {
        if (typeof item === "string") return item.trim();
        if (item && typeof item === "object" && "msg" in item) {
          const msg = (item as { msg?: unknown }).msg;
          return typeof msg === "string" ? msg.trim() : "";
        }
        return "";
      })
      .filter(Boolean);
    if (parts.length > 0) {
      return parts.join("; ").slice(0, 300);
    }
  }
  return fallback;
}

export function sanitizeDownloadFilename(raw: string): string {
  const cleaned = raw
    .replace(/[^a-zA-Z0-9._-]/g, "_")
    .replace(/\.{2,}/g, "_")
    .replace(/^[._]+/, "");
  return cleaned.length > 0 ? cleaned : "download";
}
