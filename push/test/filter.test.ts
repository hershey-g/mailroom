import { describe, expect, it } from "vitest";
import { alertPayload, candidatesFromHistory, clip, isPrimaryUnreadInbox, senderName, summaryPayload } from "../src/filter";

const add = (id: string, labelIds?: string[], threadId = "f" + id) => ({ message: { id, threadId, labelIds } });

describe("candidatesFromHistory", () => {
  it("keeps inbox unread mail that isn't in another category, once", () => {
    const out = candidatesFromHistory([
      { id: "1", messagesAdded: [add("aa0001", ["INBOX", "UNREAD", "CATEGORY_PERSONAL"]), add("aa0002", ["INBOX", "UNREAD", "CATEGORY_PROMOTIONS"])] },
      { id: "2", messagesAdded: [add("aa0001", ["INBOX", "UNREAD", "CATEGORY_PERSONAL"]), add("aa0003", ["SENT"])] },
      { id: "3", messagesAdded: [add("aa0004", ["INBOX", "UNREAD", "SPAM"]), add("aa0005", ["INBOX", "CATEGORY_PERSONAL"])] },
      { id: "4", messagesAdded: [add("aa0006", ["INBOX", "UNREAD"])] },
      { id: "5" },
    ]);
    expect(out.map((c) => c.id)).toEqual(["aa0001", "aa0006"]);
  });

  it("keeps messages with no labels in the history record for the metadata check", () => {
    expect(candidatesFromHistory([{ id: "1", messagesAdded: [add("abc123")] }]).map((c) => c.id)).toEqual(["abc123"]);
  });

  it("drops ids that aren't Gmail hex ids", () => {
    const out = candidatesFromHistory([{ id: "1", messagesAdded: [add("../x"), add("abc123", undefined, "not hex!")] }]);
    expect(out).toEqual([]);
  });

  it("handles undefined history", () => {
    expect(candidatesFromHistory(undefined)).toEqual([]);
  });
});

describe("isPrimaryUnreadInbox", () => {
  it("needs INBOX, UNREAD and CATEGORY_PERSONAL", () => {
    expect(isPrimaryUnreadInbox(["INBOX", "UNREAD", "CATEGORY_PERSONAL", "IMPORTANT"])).toBe(true);
    expect(isPrimaryUnreadInbox(["INBOX", "CATEGORY_PERSONAL"])).toBe(false);
    expect(isPrimaryUnreadInbox(["UNREAD", "CATEGORY_PERSONAL"])).toBe(false);
    expect(isPrimaryUnreadInbox(["INBOX", "UNREAD", "CATEGORY_UPDATES"])).toBe(false);
    expect(isPrimaryUnreadInbox(["INBOX", "UNREAD"])).toBe(false);
    expect(isPrimaryUnreadInbox(undefined)).toBe(false);
  });

  it("never alerts for spam, trash, drafts or your own sent mail", () => {
    for (const l of ["SPAM", "TRASH", "DRAFT", "SENT"]) {
      expect(isPrimaryUnreadInbox(["INBOX", "UNREAD", "CATEGORY_PERSONAL", l])).toBe(false);
    }
  });
});

describe("senderName", () => {
  it("parses From headers", () => {
    expect(senderName("Jane Doe <jane@x.com>")).toBe("Jane Doe");
    expect(senderName('"Doe, Jane" <jane@x.com>')).toBe("Doe, Jane");
    expect(senderName("<jane@x.com>")).toBe("jane@x.com");
    expect(senderName("jane@x.com")).toBe("jane@x.com");
    expect(senderName("")).toBe("New mail");
    expect(senderName(undefined)).toBe("New mail");
  });
});

describe("payloads", () => {
  it("builds the alert", () => {
    const p = alertPayload({ email: "me@x.com", label: "Work", sender: "Jane", subject: "Hi", threadId: "t1", messageId: "m1", badge: 3, provider: "google" });
    expect(p).toEqual({
      aps: { alert: { title: "Jane", subtitle: "Work", body: "Hi" }, badge: 3, sound: "default", "thread-id": "me@x.com", "mutable-content": 1 },
      account: "me@x.com",
      provider: "google",
      threadId: "t1",
      messageId: "m1",
    });
  });

  it("falls back for empty subject and label, and clips long text", () => {
    const p = alertPayload({ email: "me@x.com", label: "", sender: "J", subject: "", threadId: "t", messageId: "m", badge: 0, provider: "google" }) as {
      aps: { alert: { subtitle: string; body: string } };
    };
    expect(p.aps.alert.subtitle).toBe("me@x.com");
    expect(p.aps.alert.body).toBe("(no subject)");
    expect(clip("x".repeat(500), 10)).toHaveLength(10);
    expect(clip("a\u0000b\nc", 10)).toBe("a b c");
  });

  it("summarizes bursts", () => {
    expect(summaryPayload("me@x.com", "Work", 5, 9)).toMatchObject({ aps: { alert: { title: "Work", body: "5 new emails in Primary" }, badge: 9 }, provider: "google" });
    expect(summaryPayload("me@x.com", "Work", 4, 1, "microsoft")).toMatchObject({ aps: { alert: { body: "4 new emails in Focused" } }, provider: "microsoft" });
    expect(summaryPayload("me@x.com", "Home", 6, 1, "icloud")).toMatchObject({ aps: { alert: { body: "6 new emails in Inbox" } }, provider: "icloud" });
  });

  it("leaves out ids the provider has none of", () => {
    const p = alertPayload({ email: "me@icloud.com", label: "Home", sender: "J", subject: "Hi", badge: 1, provider: "icloud" });
    expect(p).not.toHaveProperty("threadId");
    expect(p).not.toHaveProperty("messageId");
    expect(p.provider).toBe("icloud");
  });
});
