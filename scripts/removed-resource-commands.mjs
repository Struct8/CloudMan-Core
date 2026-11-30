// scripts/removed-resource-commands.mjs
//
// Writes the blocks that let Terraform run the command a removed block left in
// the state, for one apply.
//
//   node removed-resource-commands.mjs <plan.json> <out.tf>
//
// <plan.json> is `terraform show -json` of a plan made without refresh, before
// the apply. <out.tf> is written when at least one block qualifies, and removed
// when none does.
//
// Exit 0: done; one line on stdout for each block that qualified or was left out.
// Exit 1: the plan could not be read, or a block has a name this script does not
//         write. stdout says which, and nothing is written.
//
// WHY. Some resources need a step Terraform's provider does not take before (or
// after) it deletes them. OCI deletes only an inactive identity domain, and the
// oracle/oci provider (9.13.0 to 9.15.0) sends DeleteDomain without deactivating
// it. The generators write such a step as a destroy-time `local-exec` of a
// `terraform_data` beside the resource. Terraform drops a destroy-time
// provisioner together with its block, so removing the component from the
// diagram and applying deletes the resource without the step: on 2026-11-30 the
// apply of stateAgentOci in Struct8/CloudManV2CICD stopped with 412 on
// DeleteDomain. Terraform 1.7 has `removed` blocks, and 1.9 provisioners inside
// them, but the engine runs 1.5.7, and the generator writes only what the
// diagram holds now: it cannot name what was removed.
//
// THE CONTRACT WITH THE GENERATORS. A `terraform_data` keeps its command in the
// state, in `input.struct8_on_delete`:
//   resource  the address of the resource the command serves;
//   command   the bash the destroy-time provisioner runs, with the values
//             Terraform resolved at the apply that wrote it.
//
// WHAT QUALIFIES. A `terraform_data` of the root module that the plan deletes
// because its block left the code (`delete_because_no_resource_config`), whose
// input holds that field, and whose `resource` the plan deletes too. For each,
// the file declares the block again with `count = 0` and a destroy-time
// provisioner that runs `self.input.struct8_on_delete.command`. Terraform moves
// the instance to [0], deletes it as out of range, and runs the command where a
// destroy would: after what depends on the block, before what it depends on.
// Measured with Terraform 1.15.8 on 2026-11-30: a removed domain, its removed
// application and the removed block; the application was deleted first, the
// command ran, and the domain was deleted after it.
//
// WHAT IS LEFT OUT. A block whose resource stays in the code is deleted without
// its command, and the line says so. The cleanup of an ECS cluster deletes the
// services of the cluster, and its block also leaves the code when the cluster
// stays and loses its last EC2 group. A block in a module, or with a key that is
// not a number, is left out the same way: no generator writes one.
//
// This script knows no provider and no resource type besides `terraform_data`.

import { existsSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export const FIELD = 'struct8_on_delete';
const TYPE = 'terraform_data';
const NAME = /^[A-Za-z_][A-Za-z0-9_-]*$/;

/** `terraform_data.x[0]` -> `terraform_data.x`. */
export function baseAddress(address) {
	return String(address).replace(/\[[^\]]*\]$/, '');
}

/** True when a plan entry deletes and creates nothing. */
function deletesOnly(change) {
	const actions = change?.change?.actions ?? [];
	return actions.length === 1 && actions[0] === 'delete';
}

/**
 * The blocks to write (`run`) and the ones left out (`skipped`, with the
 * reason), in the order of the plan.
 */
export function removedCommands(plan) {
	const changes = Array.isArray(plan?.resource_changes) ? plan.resource_changes : [];
	const byBase = new Map();
	for (const change of changes) {
		const base = baseAddress(change.address);
		if (!byBase.has(base)) byBase.set(base, []);
		byBase.get(base).push(change);
	}
	const deleted = (address) =>
		(byBase.get(baseAddress(address)) ?? []).some((c) => (c.change?.actions ?? []).includes('delete'));

	const run = [];
	const skipped = [];
	const seen = new Set();
	for (const change of changes) {
		if (change.mode !== 'managed' || change.type !== TYPE) continue;
		if (!deletesOnly(change) || change.action_reason !== 'delete_because_no_resource_config') continue;
		const entry = change.change?.before?.input?.[FIELD];
		if (entry === undefined || entry === null) continue;

		const address = change.address;
		const base = baseAddress(address);
		const resource = typeof entry.resource === 'string' ? entry.resource.trim() : '';
		const command = typeof entry.command === 'string' ? entry.command : '';
		if (change.module_address) {
			skipped.push({ address, resource, reason: 'module' });
		} else if (!/^[^[\]]+(\[\d+\])?$/.test(address)) {
			skipped.push({ address, resource, reason: 'key' });
		} else if (!resource || !command.trim()) {
			skipped.push({ address, resource, reason: 'incomplete' });
		} else if (!byBase.has(baseAddress(resource))) {
			skipped.push({ address, resource, reason: 'gone' });
		} else if (!deleted(resource)) {
			skipped.push({ address, resource, reason: 'kept' });
		} else if (!seen.has(base)) {
			seen.add(base);
			run.push({ address, base, resource });
		}
	}
	return { run, skipped };
}

/** One line for the run log, per block. */
export function describe({ address, resource, reason }) {
	switch (reason) {
		case undefined:
			return `${address} left the code: Terraform runs the command it holds when this apply deletes it, as a destroy would, and ${resource} is deleted too.`;
		case 'kept':
			return `${address} left the code and is deleted without its command: ${resource} stays in the code.`;
		case 'gone':
			return `${address} left the code and is deleted without its command: ${resource} is not in the state.`;
		case 'incomplete':
			return `${address} left the code and is deleted without its command: its ${FIELD} has no resource or no command.`;
		default:
			return `${address} left the code and is deleted without its command: the engine writes blocks of the root module without a key only.`;
	}
}

/** The configuration that declares each block again, for this apply. */
export function stubConfig(run) {
	const lines = [
		'# Written by the engine for this apply only, and removed after it',
		'# (CloudMan-Core, scripts/removed-resource-commands.mjs). Each block left the',
		'# code with a command in its state; count = 0 lets Terraform delete it and run',
		'# that command, as a destroy would.',
	];
	for (const { base } of run) {
		const name = base.slice(TYPE.length + 1);
		if (!base.startsWith(`${TYPE}.`) || !NAME.test(name)) {
			throw new Error(`the block ${base} has a name this script does not write`);
		}
		lines.push(
			'',
			`resource "${TYPE}" "${name}" {`,
			'  count = 0',
			'',
			'  provisioner "local-exec" {',
			'    when        = destroy',
			'    interpreter = ["bash", "-c"]',
			`    command     = self.input.${FIELD}.command`,
			'  }',
			'}'
		);
	}
	return `${lines.join('\n')}\n`;
}

function main(args) {
	const [planFile, outFile] = args;
	if (!planFile || !outFile) {
		console.log('Usage: node removed-resource-commands.mjs <plan.json> <out.tf>');
		return 1;
	}
	let plan;
	try {
		plan = JSON.parse(readFileSync(planFile, 'utf-8'));
	} catch (error) {
		console.log(`The plan could not be read: ${error.message}`);
		return 1;
	}
	const { run, skipped } = removedCommands(plan);
	for (const item of skipped) console.log(describe(item));
	if (run.length === 0) {
		if (existsSync(outFile)) rmSync(outFile);
		return 0;
	}
	let config;
	try {
		config = stubConfig(run);
	} catch (error) {
		console.log(`Nothing was written: ${error.message}.`);
		return 1;
	}
	writeFileSync(outFile, config);
	for (const item of run) console.log(describe(item));
	return 0;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
	process.exit(main(process.argv.slice(2)));
}
