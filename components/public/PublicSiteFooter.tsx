import Link from "next/link";
import PublicContactSection from "@/components/public/PublicContactSection";

export default function PublicSiteFooter() {
  return (
    <>
      <PublicContactSection />

      <footer className="footer">
        <div className="page-container footer-main">
          <div className="footer-brand">
            <Link className="footer-si-parik-brand" href="/#beranda" aria-label="SI PARIK BANGKA">
              <img src="/logo-si-parik-preloader.png" alt="SI PARIK BANGKA" />
            </Link>
            <p>
              Aplikasi Pendataan Pelaku Ekonomi Kreatif dan SDM Pariwisata Kabupaten Bangka.
            </p>
          </div>

          <div className="footer-column">
            <strong>Navigasi</strong>
            <Link href="/#beranda">Beranda</Link>
            <Link href="/#subsektor">Subsektor</Link>
            <Link href="/#pelaku-ekraf">Pelaku Ekraf</Link>
            <Link href="/#dokumen">Pengajuan</Link>
          </div>

          <div className="footer-column">
            <strong>Layanan</strong>
            <Link href="/#dokumen">Dokumen Pengajuan</Link>
            <Link href="/#pelaku-ekraf">Komunitas &amp; Asosiasi</Link>
            <Link href="/berita">Berita</Link>
            <Link href="/acara">Acara</Link>
            <a href="#kontak">Kontak Kami</a>
            <Link href="/akun/masuk">Akun Pengaju</Link>
            <Link href="/petugas">Portal Admin &amp; Petugas</Link>
          </div>

          <div className="footer-column footer-contact">
            <strong>Dinas Pariwisata &amp; Kebudayaan</strong>
            <span>Kabupaten Bangka</span>
            <span>Provinsi Kepulauan Bangka Belitung</span>
            <Link href="/#beranda">exotic.bangka.go.id</Link>
          </div>
        </div>

        <div className="page-container footer-bottom">
          <span>© 2026 SI PARIK BANGKA Kabupaten Bangka</span>
          <span>Dirancang untuk layanan publik yang lebih sederhana.</span>
        </div>
      </footer>
    </>
  );
}
