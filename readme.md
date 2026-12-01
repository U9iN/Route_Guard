# RouteGuard (`rgs`)






Лёгкая открытая CLI/меню-утилита на чистом POSIX `sh` (BusyBox `ash`) для роутеров на **OpenWrt**, автоматизирующая совместную работу **Podkop / NetShift (`sing-box`)** и **Zapret (`nfqws`)**.

## Превью

&lt;!-- Перетащите скриншот главного меню `rgs` прямо сюда в редакторе GitHub или положите в https://www.google.com/search?q=assets/menu.png --&gt;


&lt;details&gt;
&lt;summary&gt;Показать пример вывода &lt;code&gt;rgs diag&lt;/code&gt; и &lt;code&gt;rgs audit&lt;/code&gt;&lt;/summary&gt;

&lt;!-- Перетащите скриншот вывода `rgs diag` / `rgs audit` прямо сюда или положите в https://www.google.com/search?q=assets/diag.png --&gt;


&lt;/details&gt;

## Как это работает

```mermaid
flowchart LR
    subgraph Proxy ["Podkop / NetShift"]
        SB["sing-box config.json<br/>(VPN outbounds + DNS)"]
        UCI["UCI user lists<br/>(domains / subnets)"]
        NFT["nftables sets<br/>(PodkopTable / NetShift)"]
    end

    RGS["RouteGuard (rgs)<br/>audit / sync / cron"]

    subgraph Zapret ["Zapret (nfqws)"]
        IPEXC["zapret-ip-exclude.txt<br/>(блок # >>> rgs-auto)"]
        HOSTEXC["zapret-hosts-user-exclude.txt<br/>(блок # >>> rgs-auto)"]
        NOZ["create_ipset.sh →<br/>nft inet zapret nozapret"]
    end

    subgraph SelectiveQUIC ["Точечный QUIC (опционально)"]
        DNSM["dnsmasq-full (nftset)<br/>только googlevideo.com"]
        FW4["fw4 rgs_quic_block<br/>UDP 443 REJECT"]
    end

    SB --> RGS
    UCI --> RGS
    NFT --> RGS
    RGS --> IPEXC --> NOZ
    RGS --> HOSTEXC
    DNSM --> FW4
```

При одновременном использовании `Podkop` / `NetShift` и `Zapret` часто возникают конфликты: `nfqws` задевает IP VPN-серверов, DoH/bootstrap DNS и туннельные подсети, `nozapret` в ядре не пересобирается при обычном рестарте `Zapret`, а Android-устройства ловят задержки из-за IPv6 `AAAA` и QUIC на `googlevideo.com`.

`RouteGuard` закрывает эти проблемы без подмены ядер и без тяжёлых зависимостей (`jq` не обязателен — используется штатный `jsonfilter`).

## Быстрая установка на OpenWrt

Подключитесь к роутеру по SSH и выполните:

```sh
wget -qO /usr/bin/rgs https://raw.githubusercontent.com/U9iN/Route_Guard/main/rgs.sh && chmod +x /usr/bin/rgs && rgs
```

После установки утилита доступна из любого места командой `rgs`.

## Основные возможности

* **Аудит и управляемый блок `# >>> rgs-auto-begin/end`**
  Автоматически собирает IP VPN-аутбаундов (с резолвом через внешний bootstrap DNS), DoH/bootstrap DNS-серверы, пул FakeIP (`198.18.0.0/15`), пользовательские списки из UCI и живые скомпилированные подсети из `nftables` (`PodkopTable` / `NetShift`) с конвертацией интервалов в чистые CIDR. Обновляет `zapret-ip-exclude.txt` и `zapret-hosts-user-exclude.txt`, не трогая ручные записи, удаляет устаревшие адреса и принудительно обновляет ядерный сет `nozapret` через `create_ipset.sh`.
* **Диагностика (one-shot, удобно даже с телефона в LuCI)**
  Проверка разделения DNS (`FakeIP` vs `Direct`/`Zapret` + `AAAA`), живые HTTPS-пробы по контурам, пинг всех VPN-аутбаундов и прямой WAN IP, компактная проверка домена (`rgs check`), 15-секундный захват DNS-запросов LAN-устройства, срез зависших `SYN_SENT` в `conntrack`, читаемый разбор профилей `nfqws` по `--new`, ошибки из `logread` и задержки `URLTest` в Clash API (для `NetShift`).
* **Утилиты правки**
  Почасовая синхронизация через `cron`, добавление/удаление доменов в `exclude` и `hostlist` с проверкой `curl`, дедупликация списков `Zapret`, переключатель `--dpi-desync-fooling=ts` ↔ `badseq` (фикс `ERR_SSL_PROTOCOL_ERROR` на Windows), профиль **IPv6 / Android-гигиены** (`ra`/`dhcpv6`/`ndp` + `ula_prefix` + `filter_aaaa=1`), **точечная блокировка QUIC по доменам** (`dnsmasq nftset` → `fw4 UDP 443 REJECT`, по умолчанию только `googlevideo.com`, не затрагивая OAuth), аварийный **Direct Bypass**, бэкапы/откат и мастер первичной настройки `rgs bootstrap`.

## Команды CLI

| Команда | Описание |
| --- | --- |
| `rgs` | Интерактивное меню |
| `rgs audit` | Разовый аудит конфигов и `nozapret` (только чтение) |
| `rgs shield` | Аудит и синхронизация управляемого блока `rgs-auto` |
| `rgs sync` | Тихая синхронизация IP/подсетей/DNS (для `cron`) |
| `rgs diag` | Полная one-shot диагностика |
| `rgs ping` | Прямой внешний IP + пинг всех VPN-аутбаундов |
| `rgs check <домен>` | Сводка по домену (DNS, списки `Zapret`, HTTPS/TLS) |
| `rgs logs` | Последние ошибки `sing-box`/`Podkop`/`NetShift` и `Zapret` |
| `rgs exc <д1> [д2 ...]` | Добавить домен(ы) в `zapret-hosts-user-exclude.txt` |
| `rgs add <д1> [д2 ...]` | Добавить домен(ы) в `zapret-hosts-user.txt` |
| `rgs dedup` | Убрать дубли и лишние пустые строки в списках `Zapret` |
| `rgs ipv6 on\|off\|status` | Управление профилем IPv6 / Android |
| `rgs quic on\|off\|status` | Точечная блокировка QUIC (`dnsmasq nftset` → `fw4`) |
| `rgs quic add\|del <домен>` | Добавить или удалить домен из точечной блокировки QUIC |
| `rgs bypass [on\|off]` | Аварийный Direct Bypass (временно остановить обходы) |
| `rgs bootstrap [-y]` | Мастер первичной настройки на чистом роутере |
| `rgs restart` | Чистый перезапуск связки (`Proxy` + `create_ipset.sh` + `Zapret` + `dnsmasq`) |

## Требования

* **OpenWrt** (`fw4` / `nftables`, BusyBox `ash`).
* Установленный **Zapret** (`/opt/zapret`) и (опционально) **Podkop** или **NetShift**.
* Для точечной блокировки QUIC (`rgs quic`) требуется `dnsmasq-full` с поддержкой `nftset`.

## Лицензия

Проект распространяется под лицензией **Apache License 2.0** — подробности в файле [LICENSE](https://www.google.com/search?q=LICENSE).
