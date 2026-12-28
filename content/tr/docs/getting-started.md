---
title: "Başlangıç"
description: "Rubik'i kurun, bir LLM sağlayıcısı bağlayın ve ilk sanal tampon oturumunuzu çalıştırın."
category: "Başlangıç"
order: 1
lang: tr
doc_id: getting-started
---

Rubik, **Ruby 3.4 veya üzerini** gerektirir (`rubik.gemspec` içinde belirtilmiştir).
CI test matrisi Ubuntu'da Ruby 3.4 ve 4.0, macOS ile Windows'ta ise Ruby 4.0
ortamlarını kapsar.

## RubyGems ile kurulum

Standart kullanım için en kısa yol yayınlanmış gem paketini kurmaktır:

```sh
gem install rubik
rubik --help
```

Çalışmak istediğiniz proje dizininde etkileşimli REPL oturumunu başlatın:

```sh
rubik
```

> **Windows notu:** Depodaki CI ortamında `tree_sitter_language_pack` bağımlılığı
> için hazır ikili paket bulunmadığından Rust GNU araç zinciriyle kaynaktan derlenir
> (`RUST_TARGET=x86_64-pc-windows-gnu` ve `BINDGEN_EXTRA_CLANG_ARGS`). Derleme
> hatası alırsanız [CI içindeki Windows adımlarına](https://github.com/ozgurulukir/rubik/blob/main/.github/workflows/ci.yml)
> göz atın.

## Kaynak koddan çalıştırma

Kurulu gem paketine dokunmadan doğrudan depo üzerinden çalıştırmak için:

```sh
git clone https://github.com/ozgurulukir/rubik.git
cd rubik
bundle install
```

Platformunuza göre başlatın:

```sh
# Linux / macOS
./bin/rubik

# Tüm platformlar
ruby bin/rubik
```

```powershell
# Windows PowerShell
.\bin\rubik.ps1
```

## Bir LLM sağlayıcısı bağlama

Oturumu açmadan önce veya REPL içinden etkileşimli kurulum sihirbazını çalıştırabilirsiniz:

```sh
rubik connect
```

Sihirbaz (REPL içinde `!connect`); sağlayıcı seçimi, uç nokta ayarı, **canlı
doğrulamalı** maskeli API anahtarı girişi, model seçimi ve rol atama (`default`,
`fast`, `advanced`) adımlarından geçer. API anahtarları işletim sisteminin sır
deposunda (macOS Keychain, Windows Credential Manager, Linux secret-service)
saklanır; yapılandırma dosyası yalnızca `rubik-secret:` işaretçisini tutar.

İsterseniz anahtarı kabukta tanımlayıp sağlayıcıyı elle de ekleyebilirsiniz:

```sh
export OPENROUTER_API_KEY="your-key"
rubik
```

REPL isteminde:

```text
rubik (my_project) [main] > !provider add openrouter openai_compatible https://openrouter.ai/api/v1/chat/completions --key-env=OPENROUTER_API_KEY --model=anthropic/claude-sonnet-5.5 --context=200000 -g
rubik (my_project) [main] > !model openrouter/anthropic/claude-sonnet-5.5
```

`-g` bayrağı sağlayıcıyı global olarak `~/.rubik/config.yml` dosyasına kaydeder.

## İlk sanal tampon oturumunuz

İstemde doğrudan bir kodlama görevi verin:

```text
Bu projedeki dosyaları özetle ve küçük bir dokümantasyon iyileştirmesi öner.
```

Tamponlanan dosya düzenleme araçları değişiklikleri uygulanana kadar **bellekteki
sanal tamponda** tutar; komut güvenlik kapısından geçen shell komutları yine de
diskte değişiklik yapabilir.

| Komut | İşlev |
| :--- | :--- |
| `!diff` | Bellekte bekleyen değişikliklerin renkli unified diff çıktısını gösterir. |
| `!apply` | Hazırlanan değişiklikleri dosya bazında diske yazar (çok dosyalı uygulama tek bir işlem değildir). |
| `!undo` | Uygulanmamış tampon düzenlemelerini atıp başlangıç durumuna döner. |

> **Güvenlik notu:** Yalnızca **tamponlanmış dosya değişikliklerinde** operatör
> onayı istemek için `buffer.auto_apply: manual` ve `buffer.model_can_apply: false` ayarlarını
> kullanın. Bu ayarlar shell komutları için ek onay penceresi eklemez. OS sandbox
> varsayılan olarak kapalıdır.

## Sonraki adımlar

- CLI bayraklarını ve bang komutlarını [Kullanım ve Komutlar](/rubik/tr/docs/usage/) sayfasında inceleyin.
- Sağlayıcı, LSP ve sandbox ayarları için [Yapılandırma](/rubik/tr/docs/configuration/) rehberine geçin.
- Sanal tampon ve çalışma zamanı çekirdeği için [Mimari ve Eklentiler](/rubik/tr/docs/architecture/) belgesini okuyun.
