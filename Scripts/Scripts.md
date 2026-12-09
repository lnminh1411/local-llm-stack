# Scripts

- `Scripts\bench_llm.py`: benchmarks a running llama-server (prompt processing and generation tok/s) at a short prompt and a ~18.7k-token prompt, from the server's own timings. Run `python Scripts\bench_llm.py --url http://127.0.0.1:8081` with the model loaded; `--long`, `--gen`, `--runs` change the sizes. The prompt cache is bypassed, so every run is a cold prompt.
- `Scripts\aipipe.ps1`: sends one command to the LocalAIHost control pipe and prints the JSON reply. Run `powershell -NoProfile -File Scripts\aipipe.ps1 -c "status"` (or `model load`, `model unload force`, `restart gateway`, ...). Commands are listed in docs\service.md, Control pipe.
