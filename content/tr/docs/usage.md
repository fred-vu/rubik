---
title: "Kullanım ve Komutlar"
description: "CLI bayrakları, kalıcılık kapsamları ve Rubik REPL içindeki temel bang (!) komutları."
category: "Rehber"
order: 2
lang: tr
doc_id: usage
---

Rubik hem bir komut satırı arayüzü (`bin/rubik`) hem de bang (`!`) komutlarıyla
çalışan etkileşimli bir REPL sunar.

## CLI alt komutları ve bayrakları

| Komut | Davranış |
| :--- | :--- |
| `rubik connect [options]` | Etkileşimli sağlayıcı kurulum sihirbazını çalıştırır ve çıkar (`--global` varsayılan, `--project` destekli). |
| `rubik -v`, `--version` | `rubik version <VERSION>` yazdırıp `0` koduyla çıkar. |
| `rubik -h`, `--help` | CLI kullanım özetini gösterip `0` koduyla çıkar. |
| `rubik -c`, `--continue [SESSION_ID]` | Son kayıtlı oturumu (veya belirtilen `SESSION_ID` oturumunu) sürdürür. |
| `rubik --list-sessions` | Geçerli çalışma alanına ait geçmiş oturumları listeler. |
| `rubik -s`, `--script FILE` | `FILE` dosyasındaki komut/istemleri etkileşimsiz çalıştırır; dosya yoksa `1` ile çıkar. |
| `rubik --trust` | Geçerli çalışma alanına sormadan açıkça güvenir. |
| `rubik --no-color` | `NO_COLOR=1` ayarlayarak ANSI renklerini, banner'ı ve spinner'ı kapatır. |
| `rubik --color` | `CLICOLOR_FORCE=1` ayarlayarak pipe modunda bile renkleri zorlar. |

Açılışta çalışma alanı güven sorusu reddedilirse `rubik` `1` çıkış koduyla sonlanır.

## Kalıcılık kapsamları (Scoping)

REPL içindeki ayar ve sağlayıcı komutları üç kalıcılık katmanını destekler:

| Kapsam | Bayrak | Saklama yeri | Bildirim |
| :--- | :--- | :--- | :--- |
| **Yalnızca Oturum** | *(yok)* veya `-s` / `--session` | Yalnızca bellekte, geçerli oturum boyunca | `[Session only]` |
| **Proje Düzeyi** | `-p` veya `--project` | Proje kökündeki `.rubik/config.yml` | `[Project level (.rubik/config.yml)]` |
| **Sistem Düzeyi** | `-g` veya `--global` | Kullanıcı ev dizinindeki `~/.rubik/config.yml` | `[System level (~/.rubik/config.yml)]` |

Düz metin API anahtarları varsayılan olarak proje kapsamında reddedilir; böylece
sırların Git commit geçmişine girme riski azalır. Proje kapsamlı anahtarlar `security.allow_project_secrets` açık
olmadıkça OS sır deposuna yönlendirilir.

## Model, sağlayıcı ve sır komutları

```text
!providers                                  # Kayıtlı sağlayıcı ve modelleri listele
!connect                                    # Etkileşimli kurulum sihirbazı (global)
!connect --project                          # Bağlantıyı proje config'ine kaydet
!model                                      # Aktif rolleri ve yönlendirme durumunu göster
!model openrouter/anthropic/claude-sonnet-5.5
!provider set deepseek endpoint https://api.deepseek.com/chat/completions -g
!secrets                                    # Aktif sır deposu backend'ini göster
!secrets list                               # Sağlayıcı başına kimlik bilgisi durumu
!secrets migrate                            # Düz metin anahtarları sır deposuna taşı
```

## Tampon, diff ve anlık görüntü akışı

```text
!diff                                       # Bellekte bekleyen düzenlemeleri incele
!apply                                      # Tampondaki düzenlemeleri dosya bazında diske yaz
!undo                                       # Uygulanmamış düzenlemeleri LIFO sırasıyla at
!rollback                                   # Anlık görüntü geçmişinden geri yükle
!autoapply                                  # Tampon otomatik uygulama modunu incele/değiştir
```

Tekil dosya yazımları atomik değiştirme kullanır; ancak çok dosyalı `!apply` tek bir işletim sistemi
işlemi değildir. Bir dosya başarısız olursa kalan kirli dosyalar tamponda korunur
ve uygulanan, başarısız, bekleyen dosyalar raporlanır.

## Kod zekâsı, LSP ve MCP

- **AST ve çalışma alanı arama:** `!symbols`, `!outline`, `!refs`, `!ast`, `!context`
- **Çoklu kök dizin:** `!workspace` komutu harici dizinleri varsayılan olarak salt okunur ekler (`--rw` yazma izni verir) ve aramaya/AST indeksine dahil eder.
- **Dil sunucuları:** `!lsp` ve `!diagnostics` çalışan stdio sunucularını ve canlı derleyici hatalarını gösterir.
- **MCP sunucuları:** `!mcp` harici stdio Model Context Protocol sunucularına bağlanır ve keşfedilen araçları yaşam döngüsü yönetimli proxy olarak kaydeder.

## Uzun oturumlar, çalışma zamanı ve görevler

- **Hedef defteri:** `!goal` bağlam sıkıştırmasından etkilenmeyen revizyon denetimli hedef, görev, bulgu ve karar defteri tutar.
- **Bağlam budama:** `!prune` eski turları tur sınırlarında budar veya özetler.
- **Canlı inceleme:** `!runtime`, `!fibers`, `!agents`, `!services`, `!dmesg`, `!storage`.
- **Çalıştırma ve sandbox:** `!test`, `!lint`, `!format`, `!sh`, `!tasks`, `!sandbox`, `!subagents`.
- **Genişletme:** `!plugin` / `!plugins`, `!skill`.

Sağlayıcı, arayüz, tampon, LSP ve sandbox ayarları için [Yapılandırma](/rubik/tr/docs/configuration/)
rehberine devam edin.
