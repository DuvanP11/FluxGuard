import "./globals.css";

export const metadata = {
  title: { default: "FluxGuard", template: "%s · FluxGuard" },
  description: "Monitoreo financiero, transaccional y operacional.",
  icons: { icon: "/favicon.svg" },
  robots: { index: false, follow: false },
};
export const viewport = { themeColor: "#070629" };

export default function RootLayout({ children }) {
  return (
    <html lang="es">
      <body>{children}</body>
    </html>
  );
}
