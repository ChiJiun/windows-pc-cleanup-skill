import { describe, expect, it } from "vitest";
import { asArray, basename, dirname, errorText, formatBytes, formatSeconds, truncate } from "./format";

describe("formatBytes", () => {
  it("用 1024 進位並保留適當小數", () => {
    expect(formatBytes(0)).toBe("0 B");
    expect(formatBytes(1023)).toBe("1023 B");
    expect(formatBytes(1024)).toBe("1.0 KB");
    expect(formatBytes(1536)).toBe("1.5 KB");
    expect(formatBytes(150 * 1024 * 1024)).toBe("150 MB");
    expect(formatBytes(5 * 1024 ** 4)).toBe("5.0 TB");
  });
  it("TB 以上不再進位", () => {
    expect(formatBytes(2048 * 1024 ** 4)).toBe("2048 TB");
  });
  it("負數加上負號，無效值顯示「—」", () => {
    expect(formatBytes(-2048)).toBe("-2.0 KB");
    expect(formatBytes(Number.NaN)).toBe("—");
    expect(formatBytes(Number.POSITIVE_INFINITY)).toBe("—");
    expect(formatBytes(null)).toBe("—");
    expect(formatBytes(undefined)).toBe("—");
  });
});

describe("asArray", () => {
  it("把 PowerShell ConvertTo-Json 的純量與 null 轉回陣列", () => {
    expect(asArray([1, 2])).toEqual([1, 2]);
    expect(asArray({ a: 1 })).toEqual([{ a: 1 }]);
    expect(asArray(null)).toEqual([]);
    expect(asArray(undefined)).toEqual([]);
    expect(asArray("")).toEqual([]);
    expect(asArray(0)).toEqual([0]);
  });
});

describe("路徑小工具", () => {
  it("basename 與 dirname 同時支援 \\ 與 /", () => {
    expect(basename(String.raw`C:\Users\a\Downloads\x.pdf`)).toBe("x.pdf");
    expect(basename("C:/Users/a/Downloads/")).toBe("Downloads");
    expect(dirname(String.raw`C:\Users\a\x.pdf`)).toBe(String.raw`C:\Users\a`);
    expect(dirname("x.pdf")).toBe("x.pdf");
  });
});

describe("其他格式化", () => {
  it("errorText 處理字串、Error 與物件", () => {
    expect(errorText("boom")).toBe("boom");
    expect(errorText(new Error("bad"))).toBe("bad");
    expect(errorText({ code: 1 })).toBe('{"code":1}');
  });
  it("truncate 只在超過長度時截斷", () => {
    expect(truncate("abc", 5)).toEqual({ text: "abc", truncated: false });
    expect(truncate("abcdef", 3)).toEqual({ text: "abc", truncated: true });
  });
  it("formatSeconds 四捨五入且不為負", () => {
    expect(formatSeconds(1499)).toBe("1s");
    expect(formatSeconds(-5)).toBe("0s");
  });
});
