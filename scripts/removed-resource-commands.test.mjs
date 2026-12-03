// Cases for removed-resource-commands.mjs.
//
// The plans are shaped after `terraform show -json` of Terraform 1.15.8 for a
// state whose identity domain, its application and the block that deactivates
// the domain left the code (measured on 2026-11-30). Ids and names are
// replaced.
//
// Usage: node removed-resource-commands.test.mjs

import { execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { FIELD, baseAddress, describe, removedCommands, stubConfig } from './removed-resource-commands.mjs';

const HERE = path.dirname(new URL(import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1'));
const SCRIPT = path.join(HERE, 'removed-resource-commands.mjs');
const WORK = mkdtempSync(path.join(tmpdir(), 'removed-commands-'));

let failures = 0;
function check(label, condition, detail) {
	console.log(`${condition ? 'PASS' : 'FAIL'} - ${label}`);
	if (!condition) {
		if (detail !== undefined) console.log(`         ${detail}`);
		failures++;
	}
}

const DOMAIN = 'oci_identity_domain.agent';
const COMMAND = 'DOMAIN_URL="https://identity.sa-saopaulo-1.oci.oraclecloud.com/20160918/domains/ocid1.domain.oc1..x"\necho deactivate';

function change(address, actions, reason, before = {}, extra = {}) {
	const dot = address.indexOf('.');
	const type = address.slice(0, dot);
	const name = baseAddress(address).slice(dot + 1);
	return {
		address,
		mode: 'managed',
		type,
		name,
		change: { actions, before },
		...(reason ? { action_reason: reason } : {}),
		...extra
	};
}

const gone = 'delete_because_no_resource_config';
const helper = (address, entry, actions = ['delete'], reason = gone, extra = {}) =>
	change(address, actions, reason, { input: entry === undefined ? 'x' : { [FIELD]: entry } }, extra);

// ------------------------------------------------------------ which blocks
{
	const plan = {
		resource_changes: [
			change('oci_identity_domains_app.agent', ['delete'], gone),
			change(DOMAIN, ['delete'], gone),
			helper('terraform_data.agent_deactivate', { resource: DOMAIN, command: COMMAND })
		]
	};
	const { run, skipped } = removedCommands(plan);
	check('a removed block whose resource is deleted too qualifies', run.length === 1 && run[0].base === 'terraform_data.agent_deactivate', JSON.stringify(run));
	check('it names the resource it serves', run[0]?.resource === DOMAIN);
	check('nothing is left out', skipped.length === 0, JSON.stringify(skipped));
}

{
	const plan = {
		resource_changes: [
			change('aws_ecs_cluster.hub', ['no-op']),
			helper('terraform_data.hub_cleanup', { resource: 'aws_ecs_cluster.hub', command: 'aws ecs delete-service' })
		]
	};
	const { run, skipped } = removedCommands(plan);
	check('a block whose resource stays in the code does not qualify', run.length === 0);
	check('and the reason is that the resource stays', skipped[0]?.reason === 'kept', JSON.stringify(skipped));
	check('the line says the resource stays', describe(skipped[0]).includes('aws_ecs_cluster.hub stays in the code'), describe(skipped[0]));
}

{
	const plan = {
		resource_changes: [
			change(DOMAIN, ['update']),
			helper('terraform_data.agent_deactivate', { resource: DOMAIN, command: COMMAND })
		]
	};
	check('a resource updated in place counts as kept', removedCommands(plan).skipped[0]?.reason === 'kept');
}

{
	const plan = {
		resource_changes: [
			change(DOMAIN, ['delete', 'create'], 'replace_because_cannot_update'),
			helper('terraform_data.agent_deactivate', { resource: DOMAIN, command: COMMAND })
		]
	};
	check('a resource replaced by the apply counts as deleted', removedCommands(plan).run.length === 1);
}

{
	const plan = { resource_changes: [helper('terraform_data.agent_deactivate', { resource: DOMAIN, command: COMMAND })] };
	const { run, skipped } = removedCommands(plan);
	check('a resource that is not in the state does not qualify', run.length === 0 && skipped[0]?.reason === 'gone', JSON.stringify(skipped));
}

{
	const plan = {
		resource_changes: [
			change(DOMAIN, ['delete'], gone),
			helper('terraform_data.a', { resource: DOMAIN }),
			helper('terraform_data.b', { command: COMMAND }),
			helper('terraform_data.c', { resource: DOMAIN, command: '   ' })
		]
	};
	const { run, skipped } = removedCommands(plan);
	check('a field without a resource or a command does not qualify', run.length === 0 && skipped.every((s) => s.reason === 'incomplete') && skipped.length === 3, JSON.stringify(skipped));
}

{
	const plan = {
		resource_changes: [
			change(DOMAIN, ['delete'], gone),
			helper('terraform_data.plain', undefined),
			change('terraform_data.nothing', ['delete'], gone, {}),
			change('null_resource.cleanup', ['delete'], gone, { triggers: { [FIELD]: 'x' } })
		]
	};
	const { run, skipped } = removedCommands(plan);
	check('a block without the field, or not a terraform_data, is not mentioned', run.length === 0 && skipped.length === 0, JSON.stringify({ run, skipped }));
}

{
	const entry = { resource: DOMAIN, command: COMMAND };
	const plan = {
		resource_changes: [
			change(DOMAIN, ['delete'], gone),
			helper('terraform_data.kept_in_code', entry, ['delete', 'create'], 'replace_because_tainted'),
			helper('terraform_data.by_count', entry, ['delete'], 'delete_because_count_index'),
			helper('terraform_data.by_destroy', entry, ['delete'], null)
		]
	};
	check(
		'only a delete because the block left the code qualifies: a replacement or a count change keeps the block, and its provisioner runs anyway',
		removedCommands(plan).run.length === 0
	);
}

{
	const entry = { resource: DOMAIN, command: COMMAND };
	const plan = {
		resource_changes: [
			change(DOMAIN, ['delete'], gone),
			helper('terraform_data.agent_deactivate[0]', entry),
			helper('module.lab.terraform_data.inner', entry, ['delete'], gone, { module_address: 'module.lab', type: 'terraform_data', name: 'inner' }),
			helper('terraform_data.keyed["a"]', entry)
		]
	};
	const { run, skipped } = removedCommands(plan);
	check('an instance a failed apply left at [0] qualifies under its block', run.length === 1 && run[0].base === 'terraform_data.agent_deactivate', JSON.stringify(run));
	check('a block in a module is left out', skipped.some((s) => s.reason === 'module'));
	check('a block with a key that is not a number is left out', skipped.some((s) => s.reason === 'key'));
}

{
	const entry = { resource: DOMAIN, command: COMMAND };
	const plan = {
		resource_changes: [change(DOMAIN, ['delete'], gone), helper('terraform_data.x[0]', entry), helper('terraform_data.x[1]', entry)]
	};
	check('two instances of one block write it once', removedCommands(plan).run.length === 1);
}

check('no plan, no block', removedCommands({}).run.length === 0 && removedCommands(null).run.length === 0);

// ------------------------------------------------------------ the configuration
{
	const config = stubConfig([{ base: 'terraform_data.agent_deactivate' }]);
	check('the block is declared again by its name', config.includes('resource "terraform_data" "agent_deactivate" {'), config);
	check('with count = 0, so Terraform deletes the instance it holds', /count = 0/.test(config));
	check('the provisioner runs on destroy', /when\s+= destroy/.test(config));
	check('it runs the command kept in the state', config.includes(`command     = self.input.${FIELD}.command`));
	check('through bash', config.includes('interpreter = ["bash", "-c"]'));
	check('the command itself is not in the file', !config.includes('echo deactivate'));
}
{
	let threw = false;
	try {
		stubConfig([{ base: 'terraform_data.bad name' }]);
	} catch {
		threw = true;
	}
	check('a name HCL cannot hold is refused', threw);
}

// ------------------------------------------------------------ the script
function run(plan, { preexisting = false } = {}) {
	const dir = mkdtempSync(path.join(WORK, 'case-'));
	const planFile = path.join(dir, 'plan.json');
	const outFile = path.join(dir, 'out.tf');
	writeFileSync(planFile, typeof plan === 'string' ? plan : JSON.stringify(plan));
	if (preexisting) writeFileSync(outFile, '# left by an earlier apply\n');
	try {
		const out = execFileSync(process.execPath, [SCRIPT, planFile, outFile], { encoding: 'utf-8', stdio: ['ignore', 'pipe', 'pipe'] });
		return { code: 0, out: out.trim(), file: existsSync(outFile) ? readFileSync(outFile, 'utf-8') : null };
	} catch (e) {
		return { code: e.status ?? 1, out: String(e.stdout ?? '').trim(), file: existsSync(outFile) ? readFileSync(outFile, 'utf-8') : null };
	}
}

{
	const r = run({
		resource_changes: [change(DOMAIN, ['delete'], gone), helper('terraform_data.agent_deactivate', { resource: DOMAIN, command: COMMAND })]
	});
	check('the script writes the file and exits 0', r.code === 0 && r.file?.includes('"agent_deactivate"'), r.out);
	check('and says which block runs its command', r.out.includes('terraform_data.agent_deactivate left the code: Terraform runs the command'), r.out);
}
{
	const r = run({ resource_changes: [change(DOMAIN, ['no-op'])] }, { preexisting: true });
	check('with nothing to write, it removes the file an earlier apply left', r.code === 0 && r.file === null, r.out);
}
{
	const r = run({
		resource_changes: [change('aws_ecs_cluster.hub', ['no-op']), helper('terraform_data.hub_cleanup', { resource: 'aws_ecs_cluster.hub', command: 'x' })]
	});
	check('a block left out is named in the log, and no file is written', r.code === 0 && r.file === null && r.out.includes('stays in the code'), r.out);
}
{
	const r = run('{ not json');
	check('a plan that cannot be read exits 1', r.code === 1 && r.out.startsWith('The plan could not be read'), r.out);
}
{
	const r = run({
		resource_changes: [change(DOMAIN, ['delete'], gone), helper('terraform_data.bad name', { resource: DOMAIN, command: COMMAND })]
	});
	check('a name it does not write exits 1 and writes nothing', r.code === 1 && r.file === null, r.out);
}
{
	let code;
	try {
		execFileSync(process.execPath, [SCRIPT], { stdio: 'ignore' });
		code = 0;
	} catch (e) {
		code = e.status;
	}
	check('no argument exits 1', code === 1);
}

rmSync(WORK, { recursive: true, force: true });

if (failures) {
	console.log(`\n${failures} check(s) failed.`);
	process.exit(1);
}
console.log('\nAll checks passed.');
