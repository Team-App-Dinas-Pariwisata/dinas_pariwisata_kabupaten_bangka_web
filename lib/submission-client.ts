"use client";

import type { SubmissionField } from "@/lib/submission-config";

export const MAX_SUBMISSION_FILE_MB = 5;
export const MAX_SUBMISSION_FILE_BYTES = MAX_SUBMISSION_FILE_MB * 1024 * 1024;

const DRAFT_STORAGE_VERSION = 1;
const IDB_NAME = "siparik_submission_drafts";
const IDB_VERSION = 1;
const IDB_STORE = "files";

export type DraftFieldValue = string | boolean | File | null;

type StoredDraftMeta = {
  version: number;
  savedAt: number;
  stepIndex: number;
  values: Record<string, string | boolean>;
};

type StoredDraftFileRecord = {
  id: string;
  draftKey: string;
  fieldKey: string;
  name: string;
  type: string;
  lastModified: number;
  blob: Blob;
  savedAt: number;
};

export type LoadedSubmissionDraft = {
  savedAt: number;
  stepIndex: number;
  values: Record<string, string | boolean>;
  files: Record<string, File>;
};

export function formatFileSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return "0 B";
  if (bytes < 1024) return `${bytes} B`;
  const kb = bytes / 1024;
  if (kb < 1024) return `${Math.round(kb)} KB`;
  const mb = kb / 1024;
  return `${mb.toFixed(mb >= 10 ? 1 : 2)} MB`;
}

export function validateSubmissionFile(file: File, field: SubmissionField): string | null {
  if (file.size <= 0) {
    return `${field.label}: file kosong atau tidak dapat dibaca.`;
  }

  if (file.size > MAX_SUBMISSION_FILE_BYTES) {
    return `${field.label}: ukuran file (${formatFileSize(file.size)}) melebihi batas maksimal ${MAX_SUBMISSION_FILE_MB} MB. Silakan perkecil atau kompres file terlebih dahulu.`;
  }

  const mime = file.type.toLowerCase().split(";", 1)[0].trim();
  const ext = file.name.toLowerCase().split(".").pop() ?? "";
  const isJpeg = mime === "image/jpeg" || mime === "image/jpg" || ext === "jpg" || ext === "jpeg";
  const isPng = mime === "image/png" || ext === "png";
  const isPdf = mime === "application/pdf" || ext === "pdf";

  if (field.fileKind === "document") {
    if (!(isPdf || isJpeg || isPng)) {
      return `${field.label}: format dokumen harus PDF, JPG/JPEG, atau PNG.`;
    }
    return null;
  }

  if (!(isJpeg || isPng)) {
    return `${field.label}: format gambar harus JPG/JPEG atau PNG.`;
  }

  return null;
}

export function totalSelectedFilesBytes(values: Record<string, DraftFieldValue>): number {
  let total = 0;
  for (const value of Object.values(values)) {
    if (value instanceof File && value.size > 0) total += value.size;
  }
  return total;
}

const AUTO_COMPRESS_THRESHOLD_BYTES = 900 * 1024; // 900 KB
const MAX_IMAGE_DIMENSION = 1920;

/**
 * Mengompres foto berukuran besar langsung di browser sebelum masuk form/draft,
 * agar upload dari HP jauh lebih cepat dan tidak mudah putus/timeout.
 * - PDF tidak disentuh.
 * - JPEG dikompres (max 1920px, kualitas 0.82).
 * - PNG hanya di-resize jika > 1920px (tetap PNG agar transparansi logo terjaga).
 * - Jika gagal atau hasil tidak lebih kecil, file asli tetap dipakai.
 */
export async function compressImageIfNeeded(file: File): Promise<File> {
  if (typeof window === "undefined" || file.size <= AUTO_COMPRESS_THRESHOLD_BYTES) {
    return file;
  }

  const mime = file.type.toLowerCase().split(";", 1)[0].trim();
  const ext = file.name.toLowerCase().split(".").pop() ?? "";
  const isJpeg = mime === "image/jpeg" || mime === "image/jpg" || ext === "jpg" || ext === "jpeg";
  const isPng = mime === "image/png" || ext === "png";
  if (!isJpeg && !isPng) return file;

  let objectUrl = "";
  try {
    objectUrl = URL.createObjectURL(file);
    const img = await new Promise<HTMLImageElement>((resolve, reject) => {
      const el = new Image();
      el.onload = () => resolve(el);
      el.onerror = () => reject(new Error("Gagal membaca gambar"));
      el.src = objectUrl;
    });

    const width = img.naturalWidth || img.width;
    const height = img.naturalHeight || img.height;
    if (!width || !height) return file;

    const maxSide = Math.max(width, height);
    if (isPng && maxSide <= MAX_IMAGE_DIMENSION) {
      return file;
    }

    const scale = maxSide > MAX_IMAGE_DIMENSION ? MAX_IMAGE_DIMENSION / maxSide : 1;
    const targetW = Math.max(1, Math.round(width * scale));
    const targetH = Math.max(1, Math.round(height * scale));

    const canvas = document.createElement("canvas");
    canvas.width = targetW;
    canvas.height = targetH;
    const ctx = canvas.getContext("2d");
    if (!ctx) return file;

    ctx.drawImage(img, 0, 0, targetW, targetH);

    const outputType = isPng ? "image/png" : "image/jpeg";
    const quality = isPng ? undefined : 0.82;

    const blob = await new Promise<Blob | null>((resolve) => {
      canvas.toBlob((result) => resolve(result), outputType, quality);
    });

    if (!blob || blob.size <= 0 || blob.size >= file.size) {
      return file;
    }

    return new File([blob], file.name, {
      type: outputType,
      lastModified: file.lastModified || Date.now(),
    });
  } catch {
    return file;
  } finally {
    if (objectUrl) URL.revokeObjectURL(objectUrl);
  }
}

export function buildDraftKey(scope: "applicant" | "public", type: string, userEmail?: string): string {
  const normalizedUser = scope === "applicant"
    ? (userEmail?.trim().toLowerCase() || "anonymous")
    : "guest";
  return `siparik_draft_v${DRAFT_STORAGE_VERSION}:${scope}:${normalizedUser}:${type}`;
}

export function hasMeaningfulDraftData(
  values: Record<string, DraftFieldValue>,
  defaults: Record<string, DraftFieldValue>,
  stepIndex: number,
): boolean {
  if (stepIndex > 0) return true;
  for (const [key, value] of Object.entries(values)) {
    if (key === "konfirmasi_kebenaran") continue;
    if (value instanceof File && value.size > 0) return true;
    const defaultValue = defaults[key];
    if (typeof value === "boolean") {
      if (value !== Boolean(defaultValue)) return true;
      continue;
    }
    if (String(value ?? "").trim() !== String(defaultValue ?? "").trim()) {
      return true;
    }
  }
  return false;
}

function openDraftDb(): Promise<IDBDatabase | null> {
  if (typeof window === "undefined" || !("indexedDB" in window)) {
    return Promise.resolve(null);
  }
  return new Promise((resolve) => {
    let settled = false;
    const finish = (db: IDBDatabase | null) => {
      if (settled) return;
      settled = true;
      window.clearTimeout(timeoutId);
      resolve(db);
    };
    const timeoutId = window.setTimeout(() => finish(null), 2000);
    try {
      const request = window.indexedDB.open(IDB_NAME, IDB_VERSION);
      request.onupgradeneeded = () => {
        const db = request.result;
        if (!db.objectStoreNames.contains(IDB_STORE)) {
          const store = db.createObjectStore(IDB_STORE, { keyPath: "id" });
          store.createIndex("by_draftKey", "draftKey", { unique: false });
        }
      };
      request.onsuccess = () => finish(request.result);
      request.onerror = () => finish(null);
      request.onblocked = () => finish(null);
    } catch {
      finish(null);
    }
  });
}

function fileRecordId(draftKey: string, fieldKey: string) {
  return `${draftKey}::${fieldKey}`;
}

export function saveSubmissionDraftMeta(
  draftKey: string,
  stepIndex: number,
  values: Record<string, DraftFieldValue>,
): number | null {
  if (typeof window === "undefined") return null;
  try {
    const serializable: Record<string, string | boolean> = {};
    for (const [key, value] of Object.entries(values)) {
      if (key === "konfirmasi_kebenaran") continue;
      if (value instanceof File || value === null || value === undefined) continue;
      serializable[key] = value;
    }
    const savedAt = Date.now();
    const payload: StoredDraftMeta = {
      version: DRAFT_STORAGE_VERSION,
      savedAt,
      stepIndex,
      values: serializable,
    };
    window.localStorage.setItem(draftKey, JSON.stringify(payload));
    return savedAt;
  } catch {
    return null;
  }
}

export async function saveSubmissionDraftFile(
  draftKey: string,
  fieldKey: string,
  file: File | null,
): Promise<boolean> {
  const db = await openDraftDb();
  if (!db) return false;

  return new Promise((resolve) => {
    try {
      const tx = db.transaction(IDB_STORE, "readwrite");
      const store = tx.objectStore(IDB_STORE);
      const id = fileRecordId(draftKey, fieldKey);

      if (!file || file.size <= 0) {
        store.delete(id);
      } else {
        const record: StoredDraftFileRecord = {
          id,
          draftKey,
          fieldKey,
          name: file.name,
          type: file.type,
          lastModified: file.lastModified || Date.now(),
          blob: file,
          savedAt: Date.now(),
        };
        store.put(record);
      }

      tx.oncomplete = () => {
        db.close();
        resolve(true);
      };
      tx.onerror = () => {
        db.close();
        resolve(false);
      };
      tx.onabort = () => {
        db.close();
        resolve(false);
      };
    } catch {
      db.close();
      resolve(false);
    }
  });
}

async function loadDraftFiles(draftKey: string): Promise<Record<string, File>> {
  const db = await openDraftDb();
  if (!db) return {};

  return new Promise((resolve) => {
    try {
      const tx = db.transaction(IDB_STORE, "readonly");
      const store = tx.objectStore(IDB_STORE);
      const index = store.index("by_draftKey");
      const request = index.getAll(IDBKeyRange.only(draftKey));

      request.onsuccess = () => {
        const out: Record<string, File> = {};
        const records = (request.result ?? []) as StoredDraftFileRecord[];
        for (const record of records) {
          if (!record?.fieldKey || !record.blob) continue;
          try {
            out[record.fieldKey] = new File([record.blob], record.name || "file", {
              type: record.type || record.blob.type || "application/octet-stream",
              lastModified: record.lastModified || Date.now(),
            });
          } catch {
            // Abaikan jika browser gagal merekonstruksi File
          }
        }
        db.close();
        resolve(out);
      };
      request.onerror = () => {
        db.close();
        resolve({});
      };
    } catch {
      db.close();
      resolve({});
    }
  });
}

export function loadSubmissionDraftMeta(draftKey: string): Omit<LoadedSubmissionDraft, "files"> | null {
  if (typeof window === "undefined") return null;
  try {
    const raw = window.localStorage.getItem(draftKey);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Partial<StoredDraftMeta>;
    if (parsed && parsed.version === DRAFT_STORAGE_VERSION && parsed.values && typeof parsed.values === "object") {
      return {
        savedAt: typeof parsed.savedAt === "number" ? parsed.savedAt : Date.now(),
        stepIndex: typeof parsed.stepIndex === "number" && parsed.stepIndex >= 0 ? parsed.stepIndex : 0,
        values: parsed.values as Record<string, string | boolean>,
      };
    }
  } catch {
    return null;
  }
  return null;
}

export async function loadSubmissionDraftFiles(draftKey: string): Promise<Record<string, File>> {
  return loadDraftFiles(draftKey);
}

export async function loadSubmissionDraft(draftKey: string): Promise<LoadedSubmissionDraft | null> {
  if (typeof window === "undefined") return null;

  const meta = loadSubmissionDraftMeta(draftKey);
  const files = await loadDraftFiles(draftKey);
  const hasFiles = Object.keys(files).length > 0;

  if (!meta && !hasFiles) return null;

  return {
    savedAt: meta?.savedAt ?? Date.now(),
    stepIndex: meta?.stepIndex ?? 0,
    values: meta?.values ?? {},
    files,
  };
}

export async function clearSubmissionDraft(draftKey: string): Promise<void> {
  if (typeof window !== "undefined") {
    try {
      window.localStorage.removeItem(draftKey);
    } catch {
      // Abaikan error storage
    }
  }

  const db = await openDraftDb();
  if (!db) return;

  await new Promise<void>((resolve) => {
    try {
      const tx = db.transaction(IDB_STORE, "readwrite");
      const store = tx.objectStore(IDB_STORE);
      const index = store.index("by_draftKey");
      const cursorReq = index.openKeyCursor(IDBKeyRange.only(draftKey));

      cursorReq.onsuccess = () => {
        const cursor = cursorReq.result;
        if (cursor) {
          store.delete(cursor.primaryKey);
          cursor.continue();
        }
      };

      tx.oncomplete = () => {
        db.close();
        resolve();
      };
      tx.onerror = () => {
        db.close();
        resolve();
      };
      tx.onabort = () => {
        db.close();
        resolve();
      };
    } catch {
      db.close();
      resolve();
    }
  });
}

export async function parseApiJsonResponse<T = Record<string, unknown>>(
  response: Response,
  fallbackMessage: string,
): Promise<T> {
  let rawText = "";
  try {
    rawText = await response.text();
  } catch {
    throw new Error("Respons server terputus. Periksa koneksi internet Anda lalu coba lagi.");
  }

  let payload: (T & { message?: string }) | null = null;
  if (rawText.trim()) {
    try {
      payload = JSON.parse(rawText) as T & { message?: string };
    } catch {
      payload = null;
    }
  }

  if (!response.ok) {
    if (payload && typeof payload.message === "string" && payload.message.trim()) {
      throw new Error(payload.message);
    }
    if (response.status === 413) {
      throw new Error(
        "Ukuran total file yang diunggah melebihi batas server. Perkecil ukuran foto/dokumen (misal di bawah 2 MB per file) lalu coba kirim ulang.",
      );
    }
    if (response.status === 401) {
      throw new Error("Sesi Anda telah berakhir. Data draft tetap tersimpan—silakan muat ulang halaman dan masuk kembali.");
    }
    if (response.status === 408 || response.status === 504) {
      throw new Error(
        "Waktu pengiriman habis (timeout). Periksa koneksi internet Anda atau perkecil ukuran file, lalu coba kirim ulang.",
      );
    }
    if (response.status >= 500) {
      throw new Error(
        `Server sedang sibuk atau koneksi terputus (kode ${response.status}). Data draft Anda tetap tersimpan—silakan coba kirim ulang.`,
      );
    }
    throw new Error(fallbackMessage);
  }

  if (!payload) {
    throw new Error(
      "Respons server tidak lengkap. Jika mengunggah beberapa file besar, perkecil ukuran file lalu coba kirim ulang.",
    );
  }

  return payload;
}

export function friendlySubmitError(err: unknown, fallbackMessage: string): string {
  if (err instanceof TypeError || (err instanceof Error && /failed to fetch|networkerror|load failed/i.test(err.message))) {
    return "Koneksi internet terputus saat mengirim pengajuan. Data draft Anda tetap tersimpan—silakan coba kirim ulang.";
  }
  if (err instanceof Error && err.message.trim()) {
    return err.message;
  }
  return fallbackMessage;
}
