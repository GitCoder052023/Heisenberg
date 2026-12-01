# hello-node

The smallest app Heisenberg can host: one Node file with `/health` and
`/ready`, a Dockerfile and a `heisenberg.json`.

```bash
cp -r examples/hello-node ~/hello-node && cd ~/hello-node
git init && git add -A && git commit -m init   # then push it somewhere
hb init --force          # or edit heisenberg.json by hand
hb doctor
hb deploy
```

The end-to-end suite (`tests/e2e/run.sh`) uses this app, with the
`behaviour` file switched to make releases fail each gate on purpose.
