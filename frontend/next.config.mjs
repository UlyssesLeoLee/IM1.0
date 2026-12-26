/** @type {import('next').NextConfig} */
const nextConfig = {
  reactStrictMode: true,
  // 同源代理：网关无 CORS，浏览器直连跨源 REST 会被拦。
  // 前端默认走同源 /v1/*，由 Next 服务端转发到网关（IM_GATEWAY_PROXY 可配）。
  // WS 不走代理（Next rewrites 不转发 WebSocket），客户端直连 NEXT_PUBLIC_IM_WS_BASE。
  async rewrites() {
    const target = process.env.IM_GATEWAY_PROXY ?? "http://127.0.0.1:8080";
    return [{ source: "/v1/:path*", destination: `${target}/v1/:path*` }];
  },
};

export default nextConfig;
