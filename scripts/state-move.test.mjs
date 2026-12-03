// What state-move.mjs answers, for the move between two states
// (`move_to_state` in pipeline.sh). Needs only node.
//
// Usage:
//   node scripts/state-move.test.mjs

import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const SCRIPT = path.join(HERE, 'state-move.mjs');

let failures = 0;
function check(label, expected, got) {
	const ok = JSON.stringify(expected) === JSON.stringify(got);
	console.log(`${ok ? 'PASS' : 'FAIL'} - ${label}`);
	if (!ok) {
		console.log(`         expected: ${JSON.stringify(expected)}`);
		console.log(`         got:      ${JSON.stringify(got)}`);
		failures++;
	}
}

function run(args, input = '') {
	const r = spawnSync(process.execPath, [SCRIPT, ...args], { input, encoding: 'utf-8' });
	return { status: r.status, out: r.stdout, err: r.stderr };
}

const spec = (value) => run(['spec', JSON.stringify(value)]);

// ---------------------------------------------------------------- spec
let r = spec({
	path: 'acct/Network',
	moves: [
		{ from: 'aws_s3_bucket.logs', to: 'aws_s3_bucket.logs' },
		{ from: 'module.net.aws_vpc.main', to: 'module.net.aws_vpc.main' },
		{ from: 'aws_instance.web["a"]', to: 'aws_instance.web_2["a"]' }
	]
});
check('a valid move prints the folder, then one tab-separated pair per line', [0, [
	'acct/Network',
	'aws_s3_bucket.logs\taws_s3_bucket.logs',
	'module.net.aws_vpc.main\tmodule.net.aws_vpc.main',
	'aws_instance.web["a"]\taws_instance.web_2["a"]'
]], [r.status, r.out.trimEnd().split('\n')]);

r = spec({ path: './acct/Network/', moves: [{ from: 'a.b', to: 'a.b' }] });
check('a leading ./ and a trailing / are dropped from the folder', 'acct/Network', r.out.split('\n')[0]);

for (const [label, value] of [
	['no folder', { moves: [{ from: 'a.b', to: 'a.b' }] }],
	['an absolute folder', { path: '/etc', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['a folder that climbs out', { path: 'acct/../../x', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['a Windows folder', { path: 'C:\\x', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['the root itself', { path: '.', moves: [{ from: 'a.b', to: 'a.b' }] }],
	['no moves', { path: 'x', moves: [] }],
	['an address shaped like a flag', { path: 'x', moves: [{ from: '-state=/tmp/s', to: 'a.b' }] }],
	['an address with a space', { path: 'x', moves: [{ from: 'a.b c', to: 'a.b' }] }],
	['an address with a tab', { path: 'x', moves: [{ from: 'a.b', to: 'a.\tb' }] }],
	['the same source twice', { path: 'x', moves: [{ from: 'a.b', to: 'a.c' }, { from: 'a.b', to: 'a.d' }] }],
	['two sources to one address', { path: 'x', moves: [{ from: 'a.b', to: 'a.c' }, { from: 'a.d', to: 'a.c' }] }],
	['a list instead of an object', [{ from: 'a.b', to: 'a.b' }]]
]) {
	r = spec(value);
	check(`refused: ${label}`, [1, true, ''], [r.status, r.err.startsWith('Error: '), r.out]);
}
r = run(['spec', 'not json']);
check('refused: text that is not JSON', 1, r.status);

// ---------------------------------------------------------------- head
check('a state never written reads as empty', 'empty\n', run(['head'], '').out);
check('a state gives its serial and lineage', '7 abc-123\n', run(['head'], JSON.stringify({ version: 4, serial: 7, lineage: 'abc-123', resources: [] })).out);
check('something that is not a state is refused', 1, run(['head'], '{"x":1}').status);

// ---------------------------------------------------------------- reserial
const state = { version: 4, serial: 3, lineage: 'l', resources: [{ mode: 'managed', type: 't', name: 'n', instances: [{ attributes: { secret: 's' } }] }] };
r = run(['reserial', '12'], JSON.stringify(state));
const back = JSON.parse(r.out);
check('reserial changes the serial and nothing else', { ...state, serial: 12 }, back);
check('reserial refuses a serial that is not positive', 1, run(['reserial', '0'], JSON.stringify(state)).status);
check('reserial refuses an empty state', 1, run(['reserial', '5'], '').status);

// ---------------------------------------------------------------- pairs and lines
check('pairs', [{ from: 'a.b', to: 'a.c' }, { from: 'x.y["k"]', to: 'x.y["k"]' }],
	JSON.parse(run(['pairs'], 'a.b\ta.c\nx.y["k"]\tx.y["k"]\n').out));
check('pairs of nothing', [], JSON.parse(run(['pairs'], '').out));
check('lines', ['a.b', 'c.d'], JSON.parse(run(['lines'], 'a.b\n\nc.d\n').out));
check('an unknown command is refused', 1, run(['nope']).status);

console.log('');
if (failures === 0) {
	console.log('ALL CASES PASSED');
} else {
	console.log(`${failures} CASE(S) FAILED`);
	process.exit(1);
}
