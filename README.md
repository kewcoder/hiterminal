# Hit Workspace

Aplikasi macOS untuk bekerja dengan repositori Git dan worktree. Jalankan Claude Code atau shell di beberapa tab dan split, edit file lokal, dan lihat perubahan Git dalam satu jendela.

## Instalasi lokal

Butuh macOS 13 atau lebih baru dan Xcode Command Line Tools. Jika Command Line Tools belum terpasang, jalankan:

```sh
xcode-select --install
```

Setelah instalasi selesai, clone, build, lalu buka aplikasinya:

```sh
git clone https://github.com/kewcoder/hit-workspace.git
cd hit-workspace
./build.sh
open "build/Hit Workspace.app"
```

Build memakai arsitektur Mac yang menjalankan skrip dan menandatangani aplikasi secara lokal. Untuk memasangnya di Applications, seret **Hit Workspace.app** dari folder **build** ke **Applications**.

Shell lokal tersedia langsung. Untuk tab Claude Code, instal Claude Code secara terpisah dan masuk ke akunmu. Jika aplikasi belum menemukan executable-nya, klik **Choose executable…** di tab Claude Code.

## Menggunakan workspace

Klik **+** di sidebar **Projects** untuk membuka folder Git atau worktree. Klik proyek di sidebar untuk berpindah. Klik kanan proyek dan pilih **Open in New Window** untuk membukanya di jendela sendiri. Untuk folder baru, gunakan **File → Open Project in New Window…**. Ikon sidebar di toolbar menyembunyikan atau menampilkan kembali daftar Projects. Worktree baru dimulai dengan satu tab Claude Code. Tab dan susunan split tetap hidup saat berpindah worktree dalam aplikasi yang sama. Menutup aplikasi mengakhiri proses terminal. Saat dibuka lagi, aplikasi mengingat proyek, panel, dan path file, lalu memulai sesi terminal baru.

| Tindakan | Pintasan |
| --- | --- |
| Buka proyek atau worktree | ⌘O |
| Tab Claude Code baru | ⌘T |
| Tab shell baru | ⌥⌘T |
| Bagi pane aktif ke kanan, buka shell | ⌘D |
| Bagi pane aktif ke bawah, buka shell | ⇧⌘D |
| Tutup terminal aktif | ⌘W |
| Tampilkan atau tutup Diff | ⌘1 |
| Tampilkan atau tutup Files | ⌘2 |
| Simpan file yang terbuka di Files | ⌘S |

Klik **+** untuk tab Claude baru atau ikon terminal untuk shell baru. Seret salah satu ikon ke tepi pane untuk langsung membuat split. Seret tab atau pegangan titik di bawah pane ke area yang disorot untuk memindahkan sesi. Lepas di bar tab untuk mengurutkan tab atau memisahkan pane. Esc membatalkan drag. Klik × di bawah pane untuk menutup terminal itu. Klik terminal untuk memilih pane aktif. Masing-masing shell dapat menjalankan dev server, test runner, atau perintah Git. Saat Claude berhenti, scrollback tetap terlihat dan **Restart Claude** memulai proses baru.

## Files dan Diff

**Files** menampilkan isi worktree, termasuk direktori tersembunyi dan file yang diabaikan Git. Ketik bagian nama atau path seperti `.env` untuk menemukan konfigurasi di subfolder. Klik file di sidebar untuk mengeditnya di sebelah kanan. Daftar file tetap terlihat saat editor terbuka. Tombol dokumen dengan tanda plus membuka atau membuat file pada path relatif. Folder induknya perlu tersedia.

Editor mendukung file teks UTF-8 berukuran kurang dari 8 MiB. Penyimpanan menggunakan file sementara dalam direktori yang sama, mempertahankan permission dan mempertahankan teks, BOM serta line ending asli. Saat isi disk berubah, **Compare** memperlihatkan disk dan draft secara berdampingan. **Reload** meminta konfirmasi sebelum membuang draft. Draft hanya berada di memori. Aplikasi menyimpan metadata pilihan file, tanpa memasukkan isinya ke prompt Claude, log aplikasi, atau state pemulihan. File biner dan symlink mendapat keterangan saat dibuka.

**Working Changes** memperlihatkan perubahan tracked terhadap HEAD dan file untracked yang lolos aturan ignore. Review pull request dilakukan di GitHub. Gunakan pemilih file untuk melompat dalam patch. Pengamatan filesystem dan aktivasi window memperbarui hasil. Diff dibatasi agar patch yang sangat besar tidak menghabiskan memori.

## Claude dan Chrome

Aplikasi menjalankan executable Claude Code yang terpasang dengan `--chrome`. Jika executable belum ditemukan, pilih lokasinya melalui **Choose executable…**. Jalankan `/chrome` dalam sesi Claude untuk menghubungkan ekstensi resmi di Chrome eksternal. Login dan approval tetap berlangsung melalui Claude Code. [Dokumentasi Claude in Chrome](https://code.claude.com/docs/en/chrome)

## Pengujian

```sh
./test.sh
./window-test-build.sh
open -n -W build/WindowChecks.app
cat build/WindowChecks.log
```

Pengujian jendela memerlukan sesi desktop macOS dan menggunakan repositori sementara, proses CLI uji, dan preferensi terpisah.

Aplikasi memakai AppKit, WebKit, PTY macOS, dan Git lokal. Lisensi xterm.js yang dibundel ada di [Terminal/LICENSE-xterm.txt](Terminal/LICENSE-xterm.txt).
