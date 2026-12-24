import type { NextConfig } from "next";

// security headers below were moved here when it was deleted.
const nextConfig: NextConfig = {
  // Self-contained server bundle for the Docker image (server.js + traced deps).
  output: "standalone",

  // Do not advertise the framework version.
  poweredByHeader: false,

  // Izinkan payload multipart pengajuan (hingga 5 file x 5 MB + field form)
  // tidak terpotong di batas default 10 MB milik proxy.ts.
  experimental: {
    proxyClientMaxBodySize: "30mb",
  },

  async headers() {
    return [
      {
        source: "/(.*)",
        headers: [
          { key: "X-Content-Type-Options", value: "nosniff" },
          { key: "X-Frame-Options", value: "SAMEORIGIN" },
          { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
          {
            key: "Permissions-Policy",
            value: "camera=(), microphone=(), geolocation=(self)",
          },
          {
            key: "Strict-Transport-Security",
            value: "max-age=63072000; includeSubDomains",
          },
        ],
      },
    ];
  },
};

export default nextConfig;
