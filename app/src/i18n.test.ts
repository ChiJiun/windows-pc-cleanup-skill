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
  it("translate 代入變數，未提供的佔位符保持原樣", () => {
    expect(translate("en", "cleanup.methodOld", { days: 7 })).toContain("7");
    expect(translate("zh-TW", "summary.uptime", {})).toContain("{h}");
  });
});
