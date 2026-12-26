import type { Metadata } from "next";
import "./globals.css";

export const metadata: Metadata = {
  title: "IM1.0 — 星标会话",
  description: "IM1.0 Web 客户端 · WBS C-14 星标项目客户端入口",
};

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="zh-CN">
      <body>{children}</body>
    </html>
  );
}
