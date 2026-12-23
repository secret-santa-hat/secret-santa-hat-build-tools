#!/usr/bin/env node

/*
 * audit-dependencies - fail a release on a fixable HIGH or CRITICAL advisory
 * in the production dependencies, before anything is tagged or pushed.
 *
 * The release image is scanned by Trivy in CI with `--severity HIGH,CRITICAL
 * --ignore-unfixed`, after the tag is pushed. An advisory published that day
 * failed the scan with the release already tagged. This runs the same rules
 * against the registry advisory database first:
 *
 *   - production dependencies only ( `yarn audit --groups dependencies`, or
 *     `npm audit --omit=dev` );
 *   - HIGH and CRITICAL only;
 *   - only advisories with a fixed version;
 *   - an advisory listed in `.trivyignore` ( by CVE or GHSA id ) is skipped,
 *     so one file decides what ships anyway, here and in CI.
 *
 * Exit codes: 0 nothing to fix, 1 advisories to fix ( listed on stdout ),
 * 2 the audit could not run.
 *
 * @since  0.3.0
 */

const fs = require( 'fs' )
const path = require( 'path' )
const { spawnSync } = require( 'child_process' )

const BLOCKING = new Set( [ 'high', 'critical' ] )

/**
 * The advisory ids listed in `.trivyignore`, upper case.
 *
 * @since  0.3.0
 * @returns {Set<string>}  The ids.
 */
const ignoredIds = () => {
	const file = path.join( process.cwd(), '.trivyignore' )

	if ( ! fs.existsSync( file ) ) {
		return new Set()
	}

	return new Set(
		fs.readFileSync( file, 'utf8' )
			.split( /\r?\n/ )
			.map( ( line ) => line.replace( /#.*/, '' ).trim().split( /\s+/ )[ 0 ] )
			.filter( Boolean )
			.map( ( id ) => id.toUpperCase() )
	)
}

/**
 * Run a package manager command and return its output.
 *
 * @since  0.3.0
 * @param  {string}  command  `yarn` or `npm`.
 * @param  {Array}   args     The arguments.
 * @returns {Object}  `{ stdout, stderr, error }`.
 */
const run = ( command, args ) => {
	const options = { encoding: 'utf8', maxBuffer: 256 * 1024 * 1024, timeout: 180000 }

	/*
	 * On Windows `yarn` and `npm` are `.cmd` files, which only start through a
	 * shell. The arguments are fixed strings, so they are joined into the one
	 * command the shell reads.
	 */
	const result = process.platform === 'win32'
		? spawnSync( [ command, ...args ].join( ' ' ), { ...options, shell: true } )
		: spawnSync( command, args, options )

	return { stdout: result.stdout || '', stderr: result.stderr || '', error: result.error }
}

/**
 * The advisories `yarn audit` reports for production dependencies.
 *
 * @since  0.3.0
 * @returns {Array}  `{ name, severity, ids, fixedIn, title, url, path }` each.
 */
const yarnAdvisories = () => {
	const { stdout, stderr, error } = run( 'yarn', [ 'audit', '--groups', 'dependencies', '--json' ] )
	const rows = stdout.split( /\r?\n/ ).filter( Boolean ).map( ( line ) => {
		try {
			return JSON.parse( line )
		} catch {
			return null
		}
	} ).filter( Boolean )

	if ( error || ! rows.some( ( row ) => row.type === 'auditSummary' ) ) {
		const reason = rows.filter( ( row ) => row.type === 'error' ).map( ( row ) => row.data ).join( '\n' )

		throw new Error( reason || error?.message || stderr.trim() || 'yarn audit returned no summary.' )
	}

	return rows.filter( ( row ) => row.type === 'auditAdvisory' ).map( ( { data } ) => {
		const advisory = data.advisory

		return {
			name: advisory.module_name,
			severity: String( advisory.severity || '' ).toLowerCase(),
			ids: [ advisory.github_advisory_id, ...( advisory.cves || [] ) ].filter( Boolean ),
			fixedIn: advisory.patched_versions && advisory.patched_versions !== '<0.0.0' ? advisory.patched_versions : '',
			title: advisory.title,
			url: advisory.url,
			path: data.resolution?.path || advisory.module_name
		}
	} )
}

/**
 * The advisories `npm audit` reports for production dependencies.
 *
 * @since  0.3.0
 * @returns {Array}  `{ name, severity, ids, fixedIn, title, url, path }` each.
 */
const npmAdvisories = () => {
	const { stdout, stderr, error } = run( 'npm', [ 'audit', '--omit=dev', '--json' ] )
	let report

	try {
		report = JSON.parse( stdout )
	} catch {
		throw new Error( error?.message || stderr.trim() || 'npm audit returned no report.' )
	}

	if ( report.error ) {
		throw new Error( report.error.summary || report.error.code || 'npm audit failed.' )
	}

	return Object.values( report.vulnerabilities || {} ).flatMap( ( entry ) => ( entry.via || [] )
		.filter( ( via ) => typeof via === 'object' )
		.map( ( via ) => ( {
			name: via.name || entry.name,
			severity: String( via.severity || '' ).toLowerCase(),
			ids: [ String( via.url || '' ).split( '/' ).pop() ].filter( Boolean ),
			fixedIn: entry.fixAvailable ? 'a newer version' : '',
			title: via.title,
			url: via.url,
			path: entry.name
		} ) ) )
}

const main = () => {
	const usesYarn = fs.existsSync( path.join( process.cwd(), 'yarn.lock' ) )
	let advisories

	if ( ! usesYarn && ! fs.existsSync( path.join( process.cwd(), 'package-lock.json' ) ) ) {
		return 0
	}

	try {
		advisories = usesYarn ? yarnAdvisories() : npmAdvisories()
	} catch ( error ) {
		console.log( `The dependency audit could not run: ${ error.message }` )
		console.log( 'Run it again, or release with SSH_RELEASE_SKIP_AUDIT=1 once the image scan is known to pass.' )

		return 2
	}

	const ignored = ignoredIds()
	const seen = new Set()
	const blocking = advisories.filter( ( advisory ) => {
		const key = `${ advisory.name }|${ advisory.ids[ 0 ] || advisory.title }`

		if ( seen.has( key ) || ! BLOCKING.has( advisory.severity ) || ! advisory.fixedIn ) {
			return false
		}

		seen.add( key )

		return ! advisory.ids.some( ( id ) => ignored.has( String( id ).toUpperCase() ) )
	} )

	if ( ! blocking.length ) {
		return 0
	}

	console.log( `${ blocking.length } fixable HIGH or CRITICAL ${ blocking.length === 1 ? 'advisory' : 'advisories' } in the production dependencies. The release image scan would fail on ${ blocking.length === 1 ? 'it' : 'them' }.` )
	console.log( '' )

	blocking.forEach( ( advisory ) => {
		console.log( `  ${ advisory.severity.toUpperCase() }  ${ advisory.name }  fixed in ${ advisory.fixedIn }  ( ${ advisory.ids.join( ', ' ) } )` )
		console.log( `        via ${ advisory.path }` )
		console.log( `        ${ advisory.title }` )
	} )

	console.log( '' )
	console.log( 'Update the package, or pin the fixed version in "resolutions" ( yarn ) or "overrides" ( npm ), then release again.' )
	console.log( 'An advisory that has to ship anyway goes in .trivyignore with its reason and an expiry date.' )

	return 1
}

process.exitCode = main()
