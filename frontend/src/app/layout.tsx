import type { Metadata } from "next";
import "./globals.css";

export const metadata: Metadata = {
  title: "IM1.0 演示 — 会话星标",
  description: "C-14 会话星标入口 + C-13 WS 实时同步 (ULYS-367 / ULYS-365)",
};

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="zh-CN">
      <body>{children}</body>
    </html>
  );
}
