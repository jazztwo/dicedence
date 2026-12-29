# Dicedence

Simple sync-less password manager

Linux-only for now.

## Usage

```sh
$ dcdc Alice example.com
Password (min. 6 letters): <input your main password here>
example.com: <your generated passphrases here>
```

See `dcdc --help` for more usage.

## Clipboard support

On Linux, if you're using X11, then you need to have either `xclip` or `xsel`
installed for clipboard support to work.

## Build from source

### Prerequisite

- [Zig](https://ziglang.org) compiler (v0.17.1)

### Compile

```sh
git clone https://github.com/jazztwo/dicedence
cd dicedence
zig build install -Doptimize=safe
```
