import { describe, expect, it } from "vitest";
import type { CleanupTarget } from "./api";
import { OLDER_THAN_DAYS, cleanupArgs, cleanupTool, errorLinesNote, expectedBytes, isSelectable, parseHealth, parsePlan, parseTargets, runStatusOf } from "./cleanup";
import { translate, type TFunc } from "./i18n";

function target(over: Partial<CleanupTarget> = {}): CleanupTarget {
  return {
    Id: "chrome-cache",
    Name: "Chrome cache",
    Path: String.raw`C:\Users\a\AppData\Local\Google\Chrome\User Data\Default\Cache`,
    RealPath: String.raw`C:\Users\a\AppData\Local\Google\Chrome\User Data\Default\Cache`,
    Bytes: 1000,
    OldBytes: 300,
    Files: 10,
    Risk: "A",
    Method: "clear-folder.ps1",
    Action: "clear-folder",
    Procs: ["chrome"],
    RunningApps: [],
    ...over,
  };
}

describe("isSelectable：只有 A 類、可自動清理、相關程式沒在執行的項目能勾選", () => {
  it("A 類 clear-folder 可以勾選", () => expect(isSelectable(target())).toBe(true));
  it("B 類不能勾選", () => expect(isSelectable(target({ Risk: "B" }))).toBe(false));
  it("manual 不能勾選", () => expect(isSelectable(target({ Action: "manual" }))).toBe(false));
  it("相關程式執行中不能勾選", () => expect(isSelectable(target({ RunningApps: ["chrome"] }))).toBe(false));
  it("clean-old-files 可以勾選", () => expect(isSelectable(target({ Action: "clean-old-files" }))).toBe(true));
});

describe("清理參數", () => {
  it("清空資料夾算整個大小，清舊檔只算舊檔", () => {
    expect(expectedBytes(target())).toBe(1000);
    expect(expectedBytes(target({ Action: "clean-old-files" }))).toBe(300);
  });
  it("依方式選擇工具", () => {
    expect(cleanupTool(target())).toBe("clear_folder");
    expect(cleanupTool(target({ Action: "clean-old-files" }))).toBe("clean_old_files");
  });
  it("試跑不帶 apply，執行才帶 apply: true", () => {
    const t = target();
    expect(cleanupArgs(t, false)).toEqual({ path: t.RealPath, label: t.Name, processNames: ["chrome"] });
    expect(cleanupArgs(t, true)).toMatchObject({ apply: true });
    expect(cleanupArgs(target({ Action: "clean-old-files" }), false)).toEqual({ path: t.RealPath, olderThanDays: OLDER_THAN_DAYS });
    expect("apply" in cleanupArgs(t, false)).toBe(false);
  });
  it("runStatusOf 優先回報取消", () => {
    expect(runStatusOf({ ok: true, cancelled: true } as never)).toBe("cancelled");
    expect(runStatusOf({ ok: true } as never)).toBe("ok");
    expect(runStatusOf({ ok: false } as never)).toBe("failed");
  });
});

describe("errorLinesNote：腳本回報錯誤時的提示", () => {
  const zh: TFunc = (k, v) => translate("zh-TW", k, v);
  const en: TFunc = (k, v) => translate("en", k, v);
  const result = (errorLines: number, ok = true) => ({ ok, cancelled: false, exitCode: ok ? 0 : 1, errorLines, output: "", data: null });
  it("沒有錯誤或沒有結果時不顯示", () => {
    expect(errorLinesNote(zh, result(0))).toBeNull();
    expect(errorLinesNote(zh, null)).toBeNull();
    expect(errorLinesNote(zh, undefined)).toBeNull();
  });
  it("大於 0 時兩種語言都顯示數量，工具回成功時也顯示，狀態不變", () => {
    expect(errorLinesNote(zh, result(3))).toContain("3 個錯誤，結果可能不完整或不正確。");
    expect(errorLinesNote(en, result(3))).toContain("3 error(s); the result may be incomplete or wrong.");
    expect(errorLinesNote(en, result(1, false))).toContain("1 error(s)");
    expect(runStatusOf(result(3))).toBe("ok");
  });
});

describe("解析腳本輸出", () => {
  it("parseTargets 把單一元素轉成陣列、未知值改成安全的預設", () => {
    const r = parseTargets({
      targets: { Id: "x", Name: "X", Path: "C:\\x", Bytes: "12", Risk: "C", Action: "rm -rf", Procs: "chrome", RunningApps: null },
      recycleBin: null,
      isAdmin: "true",
    });
    expect(r).not.toBeNull();
    const t = r!.targets[0];
    expect(r!.targets).toHaveLength(1);
    expect(t.RealPath).toBe("C:\\x");
    expect(t.Bytes).toBe(0);
    expect(t.Risk).toBe("B");
    expect(t.Action).toBe("manual");
    expect(t.Procs).toEqual(["chrome"]);
    expect(t.RunningApps).toEqual([]);
    expect(r!.recycleBin).toEqual({ Count: 0, Bytes: 0 });
    expect(r!.isAdmin).toBe(false);
  });
  it("parseTargets 遇到不是物件的資料回傳 null", () => {
    expect(parseTargets(null)).toBeNull();
    expect(parseTargets([1, 2])).toBeNull();
  });
  it("parseHealth 依嚴重程度排序", () => {
    const h = parseHealth({
      findings: [
        { Severity: "info", Title: "a" },
        { Severity: "critical", Title: "b" },
        { Severity: "weird", Title: "c" },
        { Severity: "warn", Title: "d" },
      ],
      uptimeHours: 5,
    });
    expect(h!.findings.map((f) => f.Title)).toEqual(["b", "d", "a", "c"]);
    expect(h!.findings[3].Severity).toBe("info");
  });
  it("parsePlan 只認得 Move 與 Recycle", () => {
    const p = parsePlan({ planFile: "p.csv", rows: [{ Source: "a", Action: "Delete" }, { Source: "b", Action: "Recycle" }] });
    expect(p!.rows.map((r) => r.Action)).toEqual(["Move", "Recycle"]);
  });
});
