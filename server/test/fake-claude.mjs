// Stand-in for the `claude` binary in tests. Behavior is picked by FAKE_CLAUDE_MODE.
let stdin = '';
process.stdin.on('data', (d) => (stdin += d));
process.stdin.on('end', () => {
  const mode = process.env.FAKE_CLAUDE_MODE || 'ok';
  if (mode === 'hang') return setTimeout(() => {}, 60_000);
  if (mode === 'garbage') return process.stdout.write('not json');
  if (mode === 'error') return process.stdout.write(JSON.stringify({ is_error: true, result: 'Not logged in' }));
  const args = process.argv.slice(2);
  process.stdout.write(JSON.stringify({ is_error: false, result: `  echo:${stdin}|args:${args.length}  ` }));
});
