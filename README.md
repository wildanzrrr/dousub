# dousub

Turn short videos into reviewed, synchronized subtitles on a Debian server.

dousub transcribes each video locally with [whisper.cpp](https://github.com/ggml-org/whisper.cpp),
hands the draft to an agent (such as Hermes agent) for review and translation, and publishes
source, translated and bilingual SRT files. The first profile is Mandarin → casual Indonesian
for short Douyin clips.

> Status: under active development toward v0.1. See [docs/plan.md](docs/plan.md).

## License

[MIT](LICENSE)
