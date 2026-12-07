// AutoNormalScript.swift
//
// Sumber JS di bawah ini PERSIS Auto-Normal-v5.js (yang sudah lolos
// `node --check`), dibungkus raw string Swift #"""..."""# supaya backslash
// regex JS tidak perlu di-escape ulang. Jangan edit JS di sini langsung -
// edit berkas .js-nya, cek node, lalu regenerate literal ini.
// Header ==UserScript== dipertahankan untuk referensi; @match/@run-at
// yang berlaku adalah field `matches`/`atDocumentStart` di entri
// builtin (Browser.swift), bukan header ini.

import Foundation

extension BrowserExtension {

    /// Otomatisasi form inspeksi E&I (Auto Normal v5): memilih opsi
    /// Normal, mengisi angka rutin, dan menampilkan pilihan 24/25
    /// untuk suhu ruangan. Hanya berjalan di host 10.128.4.218
    /// (lihat `matches` di entri builtin) dan aktif secara default.
    static func autoNormalSource() -> String {
        return #"""
        // ==UserScript==
        // @name         Auto Normal Otomatis - E&I v5
        // @namespace    http://tampermonkey.net/
        // @version      5.0
        // @description  Otomatis memilih opsi Normal (正常Normal) dan mengisi angka rutin di form inspeksi: lampu rusak 0, frekuensi incoming 50, suhu terminal kabel 27. Untuk suhu ruangan, script menampilkan pilihan 24/25 di dalam kartu dan pengguna yang memilih. Hanya mengisi kolom yang masih kosong, hanya item yang memang ada di ruangan itu (menyesuaikan otomatis), dan tidak pernah mengklik ulang opsi yang sudah terpilih — jadi tidak mengganggu pengambilan foto dari galeri.
        // @match        *://10.128.4.218/*
        // @match        http://10.128.4.218:5000/inspection/*
        // @noframes
        // @grant        none
        // @run-at       document-end
        // ==/UserScript==

        (function () {
            'use strict';

            // Cegah pasang ganda kalau mesin mengevaluasi script dua kali di dokumen yang sama.
            if (window.__autoNormalV5) return;
            window.__autoNormalV5 = true;

            function norm(s) {
                return (s || '').replace(/\s+/g, '').toLowerCase();
            }

            // ------------------------------------------------------------------
            // Bagian 1: opsi Normal (dari v3/v4, tidak berubah perilakunya)
            // ------------------------------------------------------------------

            // Jeda pendinginan per opsi: halaman menyimpan draft + me-render ulang
            // secara async setelah satu klik. Selama jeda ini opsi yang sama tidak
            // diklik lagi, supaya tidak ada render ulang liar di tengah proses lain
            // (mis. pengambilan foto). Setelah render ulang mendarat, tombol yang
            // terpilih dikenali lewat class "selected" dan tidak pernah diklik lagi.
            var COOL_MS = 2500;
            var cooling = new Map(); // kunci stabil "itemId:optionId" -> waktu klik terakhir

            function isNormalLabel(el) {
                var t = norm(el.textContent);
                return t === 'normal' || t === '正常' || t === '正常normal';
            }

            function isVisible(el) {
                try {
                    var cs = window.getComputedStyle(el);
                    if (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return false;
                    var r = el.getBoundingClientRect();
                    return r.width > 0 && r.height > 0;
                } catch (e) { return false; }
            }

            function isSelected(button) {
                // Template halaman: tombol terpilih membawa class "selected normal"
                // atau "selected abnormal". Cek atribut ARIA juga untuk jaga-jaga.
                if (button.classList && button.classList.contains('selected')) return true;
                if (button.getAttribute) {
                    if (button.getAttribute('aria-checked') === 'true') return true;
                    if (button.getAttribute('aria-pressed') === 'true') return true;
                }
                return false;
            }

            function itemKey(button) {
                var card = button.closest ? button.closest('[data-item]') : null;
                var itemId = card && card.dataset ? card.dataset.item : '';
                var optId = button.dataset ? button.dataset.option : '';
                return itemId + ':' + optId;
            }

            function tryClick(button) {
                if (!button || button.disabled) return;
                if (typeof button.isConnected === 'boolean' && !button.isConnected) return;
                if (!isNormalLabel(button)) return;
                if (isSelected(button)) return;
                if (!isVisible(button)) return;
                var key = itemKey(button);
                var now = Date.now();
                var last = cooling.get(key);
                if (last && now - last < COOL_MS) return;
                cooling.set(key, now);
                // SATU klik asli saja. Badai event sintetis (pointerdown/mousedown/
                // mouseup + click kiriman) di v2 memicu handler halaman dua kali.
                try { button.click(); } catch (e) {}
            }

            // ------------------------------------------------------------------
            // Bagian 2: isi angka rutin (baru di v4; suhu ruangan jadi pilihan di v5)
            // ------------------------------------------------------------------
            //
            // Pencocokan berdasarkan JUDUL item + LABEL kolom, bukan nomor urut —
            // jadi tiap ruangan yang itemnya beda-beda tetap terisi yang memang ada,
            // dan yang tidak ada dilewati begitu saja. Judul dinormalisasi
            // (huruf kecil, tanpa spasi) supaya cocok untuk judul Mandarin,
            // Indonesia, maupun gabungan keduanya.
            //
            // titleGroups: daftar grup kunci; satu grup cocok kalau SEMUA kunci
            // dalam grup itu ada di judul. fieldKeys: kunci label kolom.
            // choices: kalau ada, nilainya TIDAK diisi otomatis — script menampilkan
            // tombol pilihan di dalam kartu dan pengguna yang memilih.
            var FILL_RULES = [
                // Catat suhu ruangan -> pengguna memilih 24 atau 25
                { choices: ['24', '25'], titleGroups: [['室内温度'], ['suhuruangan']], fieldKeys: ['读数'] },
                // Lampu (jumlah lampu rusak) -> 0
                { value: '0', titleGroups: [['照明lampu'], ['lampu']], fieldKeys: ['损坏个数'] },
                // Frekuensi pada panel incoming -> 50 Hz
                { value: '50', titleGroups: [['进线柜频率'], ['frekuensipadapanelincoming']], fieldKeys: ['频率', 'frekuensi'] },
                // Suhu terminal sambungan kabel -> 27 °C
                { value: '27', titleGroups: [['电缆桩头温度'], ['suhuterminal', 'kabel']], fieldKeys: ['电缆桩头温度', 'terminal'] },
                // Terminasi kabel (varian kolom angka) -> 27; kalau itemnya bertipe
                // opsi, bagian 1 sudah memilihkan Normal.
                { value: '27', titleGroups: [['电缆头'], ['terminasikabel']], fieldKeys: ['电缆头', 'terminasi'] }
            ];

            // Sekali diisi dalam satu sesi halaman, tidak diisi ulang — supaya kalau
            // pengguna menghapus/mengubah nilainya, script tidak melawannya.
            var filledKeys = new Set();
            // Kolom pilihan suhu yang sudah ditutup tanpa memilih — tidak ditanya lagi sesi ini.
            var declinedKeys = new Set();
            var CHOOSER_CLASS = 'auto-normal-chooser';

            function matchRule(titleNorm) {
                for (var i = 0; i < FILL_RULES.length; i++) {
                    var rule = FILL_RULES[i];
                    for (var g = 0; g < rule.titleGroups.length; g++) {
                        var group = rule.titleGroups[g];
                        var ok = true;
                        for (var k = 0; k < group.length; k++) {
                            if (titleNorm.indexOf(group[k]) === -1) { ok = false; break; }
                        }
                        if (ok) return rule;
                    }
                }
                return null;
            }

            function cardTitle(card) {
                var h3 = card.querySelector ? card.querySelector('h3') : null;
                var text = h3 ? h3.textContent : (card.textContent || '').slice(0, 200);
                return norm(text);
            }

            function fillKey(input, card) {
                var itemId = card && card.dataset ? card.dataset.item : '';
                var fieldId = input.dataset ? input.dataset.numeric : '';
                return itemId + ':' + fieldId;
            }

            function tryFill(input, card, value) {
                if (!input || input.disabled || input.readOnly) return;
                if (typeof input.isConnected === 'boolean' && !input.isConnected) return;
                // Hanya kolom yang masih kosong. Nilai yang sudah ada (ketikan
                // pengguna / jawaban tersimpan) tidak pernah ditimpa.
                if (String(input.value || '').trim() !== '') return;
                var key = fillKey(input, card);
                if (filledKeys.has(key)) return;
                input.value = value;
                filledKeys.add(key);
                // Jalankan handler halaman persis seperti ketikan pengguna: 'input'
                // memperbarui model + menyimpan draft, 'change' menormalkan temuan.
                // Tidak ada .focus()/.blur() — supaya keyboard tidak tiba-tiba muncul
                // dan halaman tidak melompat.
                try { input.dispatchEvent(new Event('input', { bubbles: true })); } catch (e) {}
                try { input.dispatchEvent(new Event('change', { bubbles: true })); } catch (e) {}
            }

            function removeChooser(card) {
                if (!card || !card.querySelector) return;
                var row = card.querySelector('.' + CHOOSER_CLASS);
                if (row && row.parentNode) row.parentNode.removeChild(row);
            }

            function ensureChooser(card, input, rule) {
                var key = fillKey(input, card);
                if (filledKeys.has(key) || declinedKeys.has(key)) { removeChooser(card); return; }
                if (String(input.value || '').trim() !== '') { removeChooser(card); return; }
                if (card.querySelector('.' + CHOOSER_CLASS)) return;

                var row = document.createElement('div');
                row.className = CHOOSER_CLASS;
                row.setAttribute('data-chooser-for', key);
                row.style.cssText = 'display:flex;gap:8px;align-items:center;margin:8px 0 2px;font-size:13px;';
                var label = document.createElement('span');
                label.textContent = 'Suhu ruangan:';
                label.style.cssText = 'color:#666;';
                row.appendChild(label);

                rule.choices.forEach(function (choice) {
                    var b = document.createElement('button');
                    b.type = 'button';
                    b.textContent = choice + '°C';
                    b.style.cssText = 'padding:6px 14px;border:1px solid #ccc;border-radius:8px;background:#fff;font-size:14px;cursor:pointer;';
                    b.addEventListener('click', function (ev) {
                        ev.preventDefault();
                        ev.stopPropagation();
                        tryFill(input, card, choice);
                        removeChooser(card);
                    });
                    row.appendChild(b);
                });

                var x = document.createElement('button');
                x.type = 'button';
                x.textContent = '✕';
                x.setAttribute('aria-label', 'Tutup pilihan suhu');
                x.style.cssText = 'padding:6px 10px;border:1px solid #eee;border-radius:8px;background:transparent;font-size:13px;color:#999;cursor:pointer;';
                x.addEventListener('click', function (ev) {
                    ev.preventDefault();
                    ev.stopPropagation();
                    declinedKeys.add(key);
                    removeChooser(card);
                });
                row.appendChild(x);

                // Sisipkan tepat di bawah baris kolom angkanya, di dalam kartu —
                // jadi ikut tergulir bersama kartu dan tidak menutupi pil browser.
                var numericRow = input.closest ? input.closest('.numeric-row') : null;
                if (numericRow && numericRow.parentNode) {
                    numericRow.parentNode.insertBefore(row, numericRow.nextSibling);
                } else {
                    card.appendChild(row);
                }
            }

            function processCard(card) {
                var i, j;
                var btns = card.querySelectorAll('.option-button');
                for (i = 0; i < btns.length; i++) tryClick(btns[i]);

                // Kalau pengguna mengetik manual di kartu ini, pindai ulang supaya
                // baris pilihan suhu yang sudah tidak relevan langsung hilang.
                if (card.dataset && !card.dataset.autoNormalBound) {
                    card.dataset.autoNormalBound = '1';
                    card.addEventListener('input', function () { processCard(card); }, true);
                }

                var rule = matchRule(cardTitle(card));
                if (!rule) { removeChooser(card); return; }

                // Cari kolom angka target: label cocok dulu; kalau tidak ada yang
                // cocok dan kartu hanya punya satu kolom angka, pakai kolom itu.
                var target = null;
                var rows = card.querySelectorAll('.numeric-row');
                for (i = 0; i < rows.length && !target; i++) {
                    var rowInput = rows[i].querySelector('input[data-numeric]');
                    if (!rowInput) continue;
                    var label = rows[i].querySelector('label');
                    var labelNorm = norm(label ? label.textContent : '');
                    for (j = 0; j < rule.fieldKeys.length; j++) {
                        if (labelNorm.indexOf(rule.fieldKeys[j]) !== -1) { target = rowInput; break; }
                    }
                }
                if (!target) {
                    var inputs = card.querySelectorAll('input[data-numeric]');
                    if (inputs.length === 1) target = inputs[0];
                }
                if (!target) { removeChooser(card); return; }

                if (rule.choices) {
                    ensureChooser(card, target, rule);
                } else {
                    removeChooser(card);
                    tryFill(target, card, rule.value);
                }
            }

            // ------------------------------------------------------------------
            // Pemindaian: MutationObserver saja, tanpa sapu berkala
            // ------------------------------------------------------------------

            function scanNode(node) {
                if (!node || node.nodeType !== 1) return;
                var card = null;
                if (node.matches && node.matches('.inspection-card')) {
                    card = node;
                } else if (node.closest) {
                    card = node.closest('.inspection-card');
                }
                if (card) {
                    processCard(card);
                    return;
                }
                // Di luar kartu (seharusnya tidak ada, tapi untuk jaga-jaga):
                // tetap tangani tombol opsi yang terlihat.
                if (node.matches && node.matches('.option-button')) tryClick(node);
                if (node.querySelectorAll) {
                    var btns = node.querySelectorAll('.option-button');
                    for (var i = 0; i < btns.length; i++) tryClick(btns[i]);
                }
            }

            function scan(root) {
                if (!root) return;
                // Bersihkan entri pendinginan yang sudah kedaluwarsa, sesekali saja.
                if (cooling.size > 200) {
                    var now = Date.now();
                    cooling.forEach(function (ts, k) {
                        if (now - ts > COOL_MS * 4) cooling.delete(k);
                    });
                }
                if (root.nodeType === 1) {
                    scanNode(root);
                    if (root.querySelectorAll) {
                        var cards = root.querySelectorAll('.inspection-card');
                        for (var i = 0; i < cards.length; i++) processCard(cards[i]);
                    }
                } else if (root.querySelectorAll) {
                    var all = root.querySelectorAll('.inspection-card');
                    for (var j = 0; j < all.length; j++) processCard(all[j]);
                }
            }

            function start() {
                scan(document);
                if (window.MutationObserver && document.documentElement) {
                    var mo = new MutationObserver(function (mutations) {
                        for (var i = 0; i < mutations.length; i++) {
                            var m = mutations[i];
                            if (m.type === 'childList') {
                                for (var j = 0; j < m.addedNodes.length; j++) {
                                    var node = m.addedNodes[j];
                                    if (node.nodeType === 1) scanNode(node);
                                }
                            } else if (m.type === 'attributes' && m.target) {
                                scanNode(m.target);
                            } else if (m.type === 'characterData' && m.target && m.target.parentElement) {
                                scanNode(m.target.parentElement);
                            }
                        }
                    });
                    // Form Vue dirender belakangan (tap ruangan -> form), sering jauh
                    // setelah halaman dimuat — jadi awasi DOM terus. Tidak ada sapu
                    // berkala: pengamat ini sudah menangkap setiap render ulang.
                    mo.observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ['class'] });
                }
            }

            if (document.readyState === 'loading') {
                document.addEventListener('DOMContentLoaded', start);
            } else {
                start();
            }

            // Indikator aktif
            window.addEventListener('DOMContentLoaded', function () {
                var badge = document.createElement('div');
                badge.textContent = 'Auto Normal v5 aktif';
                badge.style.cssText = 'position:fixed;bottom:8px;left:8px;background:rgba(52,199,89,0.9);color:#fff;font-size:10px;padding:3px 7px;border-radius:6px;z-index:999999;pointer-events:none;font-family:-apple-system,sans-serif;';
                document.body.appendChild(badge);
                setTimeout(function () { badge.remove(); }, 3000);
            });
        })();
        """#
    }
}
