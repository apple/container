# `config.toml` reference

> [!IMPORTANT]
> This file contains documentation for the CURRENT BRANCH. To find documentation for official releases, find the target release on the [Release Page](https://github.com/apple/container/releases) and click the tag corresponding to your release version.
>
> Example: [release 0.4.1 tag](https://github.com/apple/container/tree/0.4.1)

For a guided walk-through on setting default values, see [Container system config tutorial](./tutorials/container-system-config-tutorial.md). 

Source of truth: [`Sources/ContainerPersistence/ContainerSystemConfig.swift`](../Sources/ContainerPersistence/ContainerSystemConfig.swift). 

## Viewing your configuration

Use `container system property list` (alias `ls`) to print the merged configuration
the `container` service is actually using — combining your `config.toml` with
hardcoded defaults for anything you haven't set:

```console
% container system property list
[build]
cpus = 2
memory = "2048mb"
rosetta = true
image = "ghcr.io/apple/container-builder-shim/builder:0.13.1"

[container]
cpus = 4
memory = "1gb"

[dns]
domain = "test"

[kernel]
binaryPath = "opt/kata/share/kata-containers/vmlinux-6.18.56-208-debug"
url = "https://github.com/kata-containers/kata-containers/releases/download/4.3.1/kata-static-4.3.1-arm64.tar.zst"
digest = "sha256:2c5bf7cde334ad5307d482f45cceda496f91c9b6b96f5278c47f4f4eac1bbae6"

[network]

[registry]
domain = "docker.io"

[vminit]
image = "ghcr.io/apple/containerization/vminit:0.34.0"
```

Pass `--format json` for machine-readable output.

## Top-level schema

```toml
[build]      # builder VM resources and image
[container]  # default per-container resources
[dns]        # default DNS domain for DNS resolution on host
[kernel]     # guest kernel binary path, download URL, and digest
[network]    # default subnets for new networks
[registry]   # default registry domain
[vminit]     # default vminitd image to use
[plugin.<id>]  # zero or more plugin-scoped sections
```

All top-level sections are optional. Omitted sections fall back to their defaults wholesale.

## `[build]`

Resources and image used for the builder VM that runs `container build`.

| Key       | Type        | Default                                              | Description                                                                 |
|-----------|-------------|------------------------------------------------------|-----------------------------------------------------------------------------|
| `rosetta` | `Bool`      | `true`                                               | Whether the builder VM uses Rosetta translation for non-native architectures. |
| `cpus`    | `Int`       | `2`                                                  | CPU count for the builder VM.                                              |
| `memory`  | [MemorySize](#memorysize-format)  | `"2048mb"`                                           | RAM allocation for the builder VM. |
| `image`   | `String`    | `ghcr.io/apple/container-builder-shim/builder:<tag>` | Reference for the builder image. The tag segment is taken from the project's bundled `container-builder-shim` version. |
| `debug`   | `Bool`      | `false`                                              | Run the builder with debug logging, and with debug and profiling endpoints (pprof on port 10000, BuildKit on port 10001) that are reachable at the builder's address without authentication. `container builder start --debug` and `container build --debug` turn it on too. A builder that is running with a different setting is recreated, which stops any build in progress. |

To prevent the use of Rosetta translation during container builds on a Mac with Apple
silicon, set `rosetta = false`:

```toml
[build]
rosetta = false
```

For newly created builders using the default builder image, this selects QEMU
instead of Rosetta for x86_64 (amd64) emulation.

## `[container]`

Defaults applied when `container run` / `container create` is invoked without `--cpus` or `--memory`.

| Key      | Type       | Default | Description                                                                |
|----------|------------|---------|----------------------------------------------------------------------------|
| `cpus`   | `Int`      | `4`     | Default CPU count per container.                                           |
| `memory` | [MemorySize](#memorysize-format) | `"1g"`  | Default RAM per container. |

### `[container.dns]`

Default DNS settings applied when `container run` / `container build` / `container builder start` is invoked without `--dns`, `--dns-search`, `--dns-option`, or `--dns-domain`. CLI flags override these values.

| Key            | Type        | Default | Description                                                          |
|----------------|-------------|---------|----------------------------------------------------------------------|
| `domain`       | `String?`   | unset   | DNS domain appended to container hostnames.                          |
| `nameservers`  | `[String]?` | unset   | DNS nameservers configured in the container's resolver.              |
| `searchDomains`| `[String]?` | unset   | DNS search domains configured in the container's resolver.           |
| `options`      | `[String]?` | unset   | DNS options (e.g. `"ndots:2"`) configured in the container's resolver. |

See [Networking: Set default DNS settings for containers](./networking.md#set-default-dns-settings-for-containers) for the walkthrough.

## `[dns]`

| Key      | Type      | Default | Description                                                                |
|----------|-----------|---------|----------------------------------------------------------------------------|
| `domain` | `String?` | unset   | Local DNS domain appended to container hostnames (e.g. `"test"` makes `my-web-server` resolvable as `my-web-server.test`). When unset, no domain is appended. See [Networking: Set up DNS-based container names](./networking.md#set-up-dns-based-container-names) for the full walkthrough. |

## `[kernel]`

Guest kernel used when launching container VMs. Defaults change per release as kernels are bumped — check the [source](../Sources/ContainerPersistence/ContainerSystemConfig.swift) for current values.

| Key          | Type      | Default                                                                                                | Description                                                                  |
|--------------|-----------|--------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------|
| `binaryPath` | `String`  | `"opt/kata/share/kata-containers/vmlinux-6.18.56-208-debug"`                                           | Path **inside** the downloaded kernel archive that points to the kernel binary. |
| `url`        | `URL`     | `"https://github.com/kata-containers/kata-containers/releases/download/4.3.1/kata-static-4.3.1-arm64.tar.zst"` | Archive to download when no kernel is installed. Encoded and decoded as a plain string in TOML. |
| `digest`     | `String`  | `"sha256:2c5bf7cde334ad5307d482f45cceda496f91c9b6b96f5278c47f4f4eac1bbae6"`                             | Expected digest for the archive, for example `sha256:<hex>`. Required when configuring a custom `url`. |

## `[network]`

Default subnets used when creating networks without explicit `--subnet` / `--subnet-v6` flags.

| Key        | Type       | Default | Description                                                                                       |
|------------|------------|---------|---------------------------------------------------------------------------------------------------|
| `subnet`   | [CIDRv4?](#cidrv4--cidrv6)  | unset   | IPv4 CIDR (e.g. `"192.168.100.0/24"`). When unset, the system auto-allocates a non-overlapping subnet. |
| `subnetv6` | [CIDRv6?](#cidrv4--cidrv6)  | unset   | IPv6 CIDR (e.g. `"fd00:abcd::/64"`). When unset, the system auto-allocates.                       |

## `[registry]`

| Key      | Type     | Default      | Description                                                                                                  |
|----------|----------|--------------|--------------------------------------------------------------------------------------------------------------|
| `domain` | `String` | `"docker.io"` | Registry assumed when an image reference omits the registry host (e.g. `alpine` → `docker.io/library/alpine`). |

## `[vminit]`

| Key     | Type     | Default                                                | Description                                                                                              |
|---------|----------|--------------------------------------------------------|----------------------------------------------------------------------------------------------------------|
| `image` | `String` | `ghcr.io/apple/containerization/vminit:<tag>`     | Reference for the `vminitd` image used to boot container VMs. The tag segment is taken from the project's bundled `containerization` version.  |

## `[plugin.<id>]`

Plugins can ship their own configuration schemas under `[plugin.<id>]`, where `<id>` is the plugin's identifier. Each plugin defines and reads its own section — values under one plugin's section cannot leak into another's. Consult the documentation for the specific plugin you want to configure.

| Key                | Type     | Notes                                                                                       |
|--------------------|----------|---------------------------------------------------------------------------------------------|
| `<plugin-defined>` | varies   | Schema is defined by the plugin. TODO: Add tutorial on setting plugin specific values. |

## Type formats

### MemorySize format

Quoted string with a numeric prefix and a binary unit suffix. Parsing is case-insensitive; the suffix may be one of:

| Suffix family       | Unit                     | Example values         |
|---------------------|--------------------------|------------------------|
| `b`                 | bytes                    | `"1024b"`              |
| `k`, `kb`, `kib`    | kibibytes (1024 bytes)   | `"512k"`, `"512kb"`    |
| `m`, `mb`, `mib`    | mebibytes (1024 KiB)     | `"2048mb"`             |
| `g`, `gb`, `gib`    | gibibytes (1024 MiB)     | `"4g"`, `"4gb"`        |
| `t`, `tb`, `tib`    | tebibytes                | `"1t"`                 |
| `p`, `pb`, `pib`    | pebibytes                | `"1p"`                 |

All units are **binary** (powers of 1024), even when written with `kb`/`mb`/`gb`. The encoded form uses lowercase suffix `b`/`kb`/`mb`/`gb`/`tb`/`pb`, e.g. a value parsed from `"2g"` is emitted as `"2gb"`.

A bare integer (e.g. `"2048"`) parses as bytes.

Source: [`Sources/ContainerPersistence/Measurement+Parse.swift`](../Sources/ContainerPersistence/Measurement+Parse.swift).

### `CIDRv4` / `CIDRv6`

Quoted string. IPv4 example: `"192.168.100.0/24"`. IPv6 example: `"fd00:abcd::/64"`. The loader rejects invalid CIDR strings at decode time.
