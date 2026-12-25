import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it } from "vitest";
import type { Lang, ToolCall } from "../api";
import { I18nProvider } from "../i18n";
import { ToolCard } from "./ToolCard";

const call: ToolCall = { id: "1", name: "organize_plan", arguments: {} };

/** 收合時看得到的部分：<summary> 裡的內容 */
function summaryOf(lang: Lang, errorLines: number): string {
  const result = { ok: true, cancelled: false, exitCode: 0, errorLines, output: "x", data: null };
  const card = createElement(ToolCard, { call, run: { status: "ok", result } });
  const html = renderToStaticMarkup(createElement(I18nProvider, { initial: lang, children: card }));
  return html.slice(html.indexOf("<summary>"), html.indexOf("</summary>"));
}

describe("ToolCard：收合時的標題列", () => {
  it("腳本有回報錯誤時，在狀態旁標示數量，狀態不變", () => {
    expect(summaryOf("zh-TW", 2)).toMatch(/完成<\/span><span class="warn-text">2 個錯誤</);
    expect(summaryOf("en", 2)).toMatch(/Done<\/span><span class="warn-text">2 error\(s\)</);
  });
  it("沒有錯誤時不標示", () => {
    expect(summaryOf("zh-TW", 0)).not.toContain("warn-text");
    expect(summaryOf("en", 0)).not.toContain("warn-text");
  });
});
