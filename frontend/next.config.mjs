// REST 走 Next rewrites 同源代理 —— im-gateway 没有 CORS 中间件,
// 浏览器直连 8080 会被 CORS 拦。WebSocket 不受 CORS 约束, 直连网关
// (NEXT_PUBLIC_IM_WS_URL), 不经过 Next(Next rewrites 不代理 WS upgrade)。
const gateway = process.env.IM_GATEWAY_URL ?? "http://127.0.0.1:8080";

/** @type {import('next').NextConfig} */
const nextConfig = {
  reactStrictMode: true,
  async rewrites() {
    return [{ source: "/api/v1/:path*", destination: `${gateway}/v1/:path*` }];
  },
};

export default nextConfig;
