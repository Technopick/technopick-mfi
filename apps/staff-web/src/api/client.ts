import type { components } from "./schema";

export type Schemas = components["schemas"];

/** RFC 9457 problem details returned by the API. */
export interface Problem {
  status: number;
  title: string;
  detail?: string;
  code?: string;
}

export class ApiError extends Error {
  constructor(public readonly problem: Problem) {
    super(problem.detail ?? problem.title);
  }
}

/** A file the API returned, with the register reference it carries (PDF statements, ADR-0060). */
export interface Download {
  blob: Blob;
  filename: string;
  reference: string | null;
}

export interface Api {
  get<T>(path: string): Promise<T>;
  post<T>(path: string, body?: unknown): Promise<T>;
  put<T>(path: string, body?: unknown): Promise<T>;
  /** GET a file (not JSON). */
  download(path: string): Promise<Download>;
  /** POST a file as its own content type; the answer is JSON. */
  upload<T>(path: string, file: Blob, contentType: string): Promise<T>;
}

/** Minimal JSON client: bearer token, problem-details errors, no retries (writes are idempotent by key). */
export function createApi(baseUrl: string, token: () => string | null, fetchFn: typeof fetch = fetch): Api {
  function headersFor(accept: string, contentType?: string): Record<string, string> {
    const headers: Record<string, string> = { Accept: accept };
    const t = token();
    if (t) headers.Authorization = `Bearer ${t}`;
    if (contentType) headers["Content-Type"] = contentType;
    return headers;
  }
  async function fail(response: Response): Promise<never> {
    const text = await response.text();
    let p: Partial<Problem> = {};
    try { p = text ? (JSON.parse(text) as Partial<Problem>) : {}; } catch { /* not a problem document */ }
    throw new ApiError({
      status: response.status,
      title: p.title ?? (response.status === 403 ? "Not allowed" : response.statusText || "Request failed"),
      detail: p.detail,
      code: p.code,
    });
  }
  async function call<T>(method: string, path: string, body?: unknown): Promise<T> {
    const response = await fetchFn(baseUrl + path, {
      method,
      headers: headersFor("application/json", body === undefined ? undefined : "application/json"),
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    if (!response.ok) return fail(response);
    const text = await response.text();
    return (text ? JSON.parse(text) : undefined) as T;
  }
  async function download(path: string): Promise<Download> {
    const response = await fetchFn(baseUrl + path, { method: "GET", headers: headersFor("application/pdf, application/json, application/problem+json") });
    if (!response.ok) return fail(response);
    const disposition = response.headers.get("Content-Disposition") ?? "";
    const name = /filename="?([^";]+)"?/.exec(disposition)?.[1] ?? "download";
    return { blob: await response.blob(), filename: name, reference: response.headers.get("X-Statement-Reference") };
  }
  async function upload<T>(path: string, file: Blob, contentType: string): Promise<T> {
    const response = await fetchFn(baseUrl + path, { method: "POST", headers: headersFor("application/json", contentType), body: file });
    if (!response.ok) return fail(response);
    const text = await response.text();
    return (text ? JSON.parse(text) : undefined) as T;
  }
  return {
    get: (path) => call("GET", path),
    post: (path, body) => call("POST", path, body),
    put: (path, body) => call("PUT", path, body),
    download,
    upload,
  };
}

/** A fresh idempotency key per user action, so a double click never creates two records. */
export function newIdempotencyKey(): string {
  return crypto.randomUUID();
}

/** Hands a downloaded file to the browser's save dialog. */
export function saveFile(d: Download): void {
  if (typeof URL.createObjectURL !== "function") return;   // not in a browser (tests)
  const url = URL.createObjectURL(d.blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = d.filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}
