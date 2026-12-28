---
title: "Mimari ve Eklentiler"
description: "Spatiotemporal birleştirilebilirlik, sanal tampon değişmezleri, hibrit AST zekâsı, eşzamanlılık ve özel eklentiler."
category: "İç Yapı"
order: 4
lang: tr
doc_id: architecture
---

Rubik, **Spatiotemporal Birleştirilebilirlik** ve **bellek içi sanal tampon**
ilkeleri üzerine Ruby 3.4+ ile inşa edilmiş modüler bir kodlama ortamıdır.

## Temel tasarım değişmezleri

1. **Tampon Tasarımı (Buffer Design):** Dosya düzenleme araçları değişiklikleri
   doğrudan diske yazmak yerine `Rubik::Buffer::Manager` içinde tutar ve `!apply`
   (`apply_buffer`) ile diske aktarır. `SnapshotStore` bağlı olduğunda uygulama
   öncesi anlık görüntü ve `ApplyIntentLog` yazarak yarım kalan uygulamaların
   sonraki açılışta kurtarılmasını destekler; store bağlı olmayan başsız yöneticiler
   kurtarma günlüğü olmadan dosya bazında düz yazıma düşer.
2. **LIFO Temizleme Sözleşmesi (Ω):** Yönetilen çalışma zamanı etkileri (araç,
   adaptör, dil sunucusu, servis) uygulandığı noktada `ctx.on_dispose` ile
   temizleme tersini kaydeder. Bağlam kapatıldığında veya etkinleştirme yarıda
   kaldığında kayıtlı tersler ters kronolojik sırayla çalıştırılır; önceki bir
   servis geri yüklenemezse sonuç tamamlanmamış rollback olarak raporlanır.
3. **Falsy-Safe Coeffect Semantiği:** Bileşenler bağımlılıklarını `Rubik::Coeffects`
   anahtarlarıyla açıkça bildirir ve `ctx.require` ile okur. `false` geçerli bir
   bağımlılık değeri olduğundan (örneğin `sandbox: false`), varlık kontrolü `nil?`
   ile yapılır.
4. **Döngüsüz Bileşen Grafiği (DAG):** `lib/rubik/` altındaki bileşenler arası
   `require` kenarları test paketinde döngüsüz bir grafik olarak kontrol edilir. `require "rubik/runtime/kernel"`,
   `require "rubik/ast"`, `require "rubik/buffer"` ve `require "rubik/security"` gibi
   hafif giriş noktaları ayrı olarak gömülebilir.

## Bileşen katmanları

| Katman | Modüller | Sorumluluk |
| :--- | :--- | :--- |
| **Birleştirme ve Arayüz** | `repl`, `ui`, `cli`, `connect` | Etkileşimli kabuk, 15 komut modülü, `ServiceCatalog`, canlı TUI, çalışma alanı güveni. |
| **Orkestrasyon** | `orchestrator`, `subagent_contract`, `transcript`, `prompt` | Ajan döngüsü, `TurnExecutor`, alt ajan denetçisi, `GoalLedger`, bağlam sıkıştırma. |
| **Modeller ve Araçlar** | `llm`, `tools`, `mcp`, `lsp`, `adapter` | Sağlayıcı kayıt defteri ve failover, 37 yerleşik araç + skill proxy, MCP stdio istemcisi, LSP yöneticisi. |
| **Kod Zekâsı** | `ast`, `context`, `text` | Prism (Ruby) + Tree-Sitter (9 gramer), sembol/çağrı grafiği, yerel ripgrep/Git hızlı yolları. |
| **Güvenlik ve Yalıtım** | `security`, `sandbox`, `buffer` | Tree-Sitter komut sınıflandırıcısı (200 CLI kuralı), Bubblewrap/Docker/Podman sürücüleri, sanal tampon. |
| **Çekirdek ve Çalışma Zamanı** | `runtime`, `kernel`, `concurrency`, `config`, `storage` | `Context`, `ComponentFiber`, `Dmesg`, `Init`, Fiber Scheduler olay döngüsü, `rubik://storage` ve Vakanüvis. |

## Hibrit AST ve eşzamanlılık

- **Hibrit AST:** Ruby dosyaları dahili **Prism** ayrıştırıcısıyla işlenir. Python,
  Go, Rust, TypeScript, TSX, JavaScript/JSX, C, C++ ve Zig ise `tree_sitter_language_pack`
  aracılığıyla yapılandırılmış durumlarla (`:ok`, `:partial`, `:failed`, `:unavailable`)
  ayrıştırılır. Tree-Sitter kullanılamadığında regex çıkarıcılarına düşülür; başarısız
  yeniden indeksleme önceki sembolleri silmez.
- **Eşzamanlı I/O:** `Rubik::Concurrency`, saf standart kütüphane Ruby Fiber Scheduler
  olay döngüsüyle desteklenen bloklayan I/O işlemlerini (`Net::HTTP`, pipe, `sleep`)
  tek thread üzerinde örtüşmeli yürütür. CPU işlerini paralelleştirmez ve
  `RUBIK_FIBER_SCHEDULER=off` ile kapatılabilir.
- **Güvenli Komut AST:** Bash ve PowerShell komutları çalıştırılmadan önce 200
  yapılandırılmış CLI kuralıyla AST düzeyinde denetlenir.

## Rubik'i özel araç ve komutlarla genişletme

Eklentiler global (`~/.rubik/`) veya proje bazlı (`.rubik/`) olarak konumlanabilir.
SHA-256 manifest dosyaları değiştirilmiş kaynakları tespit eder.

> **Güven notu:** Yüklenen Ruby eklentileri ana süreçte keyfi Ruby kodu çalıştırır
> ve sandbox içine alınmaz.

### Özel ajan aracı (`BaseTool`)

```ruby
# frozen_string_literal: true
# .rubik/tools/database_query.rb

require "rubik/tools/base"

module Rubik
  module Tools
    class DatabaseQueryTool < BaseTool
      def initialize(db_client = nil)
        super(
          name: "database_query",
          aliases: %w[db_query sql_exec],
          description: "Geliştirme veritabanında salt okunur SQL sorgusu çalıştırır",
          risk: :read,
          params_schema: {
            type: "object",
            properties: {
              query: { type: "string", description: "Çalıştırılacak SQL sorgusu" },
              limit: { type: "integer", description: "Azami satır (varsayılan: 50)" }
            },
            required: ["query"]
          }
        )
        @db_client = db_client
      end

      def execute(args = {})
        sql = (args["query"] || args[:query]).to_s.strip
        return "Error: query parameter is required." if sql.empty?

        @db_client ? @db_client.query(sql) : "Mock: Executed #{sql}"
      end
    end
  end
end
```

### Özel REPL bang komutu

`.rubik/commands/` altında bir Ruby proc tanımlayın:

```ruby
# .rubik/commands/db_seed.rb
# Description: Seed the development database with mock records [project]

->(args, output, shell) {
  output.puts "Geliştirme veritabanı dolduruluyor..."
  output.puts "Tamamlandı."
}
```

Açık 3 argümanlı proc (`->(args, output, shell)`) operatör güveninde tam kabuk
erişimiyle çalışır; çıplak gövdeli komut dosyaları yalnızca `output` ve güvenli
coeffect'leri sunan yalıtılmış bir bağlamda yürütülür.
