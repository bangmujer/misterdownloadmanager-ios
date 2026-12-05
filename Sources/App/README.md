# App — kerangka aplikasi

Kode yang mengikat semuanya: entry point (`MDMApp`), tab bar utama
(`ContentView`), sistem desain + tema (`DesignSystem`), model bersama
(`Models`), tampilan sekunder lintas aplikasi (`SecondaryViews`),
`KeyboardDismiss`, dan penyimpanan rahasia Keychain (`SecretsStore`).

Aturan: tidak ada logika fitur di sini — fitur tinggal di foldernya
masing-masing dan dipanggil dari sini.
