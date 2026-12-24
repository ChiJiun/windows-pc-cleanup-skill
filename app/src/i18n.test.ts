import { describe, expect, it } from "vitest";
import { MESSAGE_KEYS, translate } from "./i18n";

const placeholders = (s: string) => [...s.matchAll(/\{(\w+)\}/g)].map((m) => m[1]).sort();

describe("i18n", () => {
  it("每則訊息兩種語言都有內容", () => {
    for (const k of MESSAGE_KEYS) {
      expect(translate("zh-TW", k).trim(), k).not.toBe("");
      expect(translate("en", k).trim(), k).not.toBe("");
    }
  });
  it("兩種語言的佔位符相同，換語言時不會漏掉數字或名稱", () => {
    for (const k of MESSAGE_KEYS) {
      expect(placeholders(translate("en", k)), k).toEqual(placeholders(translate("zh-TW", k)));
    }
  });
  it("非本機 http 的地端模型位址：說明除了 https 以外的做法（Ollama／LM Studio 本身沒有 https）", () => {
    for (const lang of ["zh-TW", "en"] as const) {
      const s = translate(lang, "connect.local.unsupported");
      expect(s, lang).toContain("https");
      expect(s, lang).toContain("SSH");
      expect(s, lang).toContain("http://localhost:");
    }
  });
  it("translate 代入變數，未提供的佔位符保持原樣", () => {
    expect(translate("en", "cleanup.methodOld", { days: 7 })).toContain("7");
    expect(translate("zh-TW", "summary.uptime", {})).toContain("{h}");
  });
});
