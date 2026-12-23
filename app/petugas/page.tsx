import Link from "next/link";
import { redirect } from "next/navigation";
import { LoginForm } from "@/components/portal/LoginForm";
import { getPageUser } from "@/lib/auth";

export default async function LoginPage() {
  const user = await getPageUser();
  if (user?.role === "admin") redirect("/admin/petugas");
  if (user?.role === "petugas") redirect("/dashboard");
  if (user?.role === "pengaju") redirect("/akun");

  return (
    <main className="auth-page">
      <div className="auth-visual">
        <Link href="/" className="auth-back">← Beranda</Link>
        <div className="auth-visual-copy">
          <p>SI PARIK BANGKA KABUPATEN BANGKA</p>
          <h2>Satu portal untuk verifikasi pengajuan dan pengelolaan informasi kreatif.</h2>
          <span>Admin mengelola akun petugas. Petugas memverifikasi pengajuan Pelaku Ekraf, SDM Pariwisata, serta Komunitas/Asosiasi/Lembaga dan mengelola Berita, Acara, Laporan, serta Pengaturan.</span>
        </div>
      </div>
      <LoginForm />
    </main>
  );
}
