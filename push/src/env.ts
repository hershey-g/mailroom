export interface Env {
  DB: D1Database;

  // vars
  PUBLIC_URL: string;
  GOOGLE_PUBSUB_TOPIC: string;
  PUBSUB_SERVICE_ACCOUNT: string;
  /** Optional override; defaults to `${PUBLIC_URL}/pubsub`. */
  PUBSUB_AUDIENCE?: string;
  APNS_ENV: string;
  APNS_TOPIC: string;
  APNS_TEAM_ID: string;

  // secrets
  TOKEN_KEY: string;
  GOOGLE_CLIENT_ID: string;
  GOOGLE_CLIENT_SECRET: string;
  APNS_KEY_P8: string;
  APNS_KEY_ID: string;
  /** Microsoft identity platform app (Entra app registration). Only needed for Outlook accounts. */
  MS_CLIENT_ID: string;
  MS_CLIENT_SECRET: string;
}

export type Provider = "google" | "microsoft" | "icloud";

export function asProvider(s: unknown): Provider {
  return s === "microsoft" || s === "icloud" ? s : "google";
}

export const GMAIL_SCOPE = "https://www.googleapis.com/auth/gmail.metadata";
/** The custom URL scheme the iPhone app listens on for the end of the connect flow. */
export const APP_CALLBACK = "mailroom://connected";

/** Delegated Graph scopes for Outlook alerts. Mail.ReadBasic reads sender, subject and flags, never bodies. */
export const MS_SCOPES = "offline_access User.Read Mail.ReadBasic";
