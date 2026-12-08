
import Rule exposing [Input, Output, Provider]
import Target

Npm :: [].{

	PackageInfo : { tarball : Str, package_name : Str, policy : Str, publish_files : U64 }

	provider : PackageInfo -> Provider
	provider = |info| {
		name: provider_name,
		fields: [{ key: "tarball", value: String(info.tarball) }, { key: "package_name", value: String(info.package_name) }, { key: "policy", value: String(info.policy) }, { key: "publish_files", value: Depset(info.publish_files) }],
	}

	add_provider : Output, PackageInfo -> Output
	add_provider = |out, info| { ..out, providers: out.providers.append(Npm.provider(info)) }

	from_deps : Input -> Try(PackageInfo, Str)
	from_deps = |input| {
		infos = Target.dep_providers(input, provider_name, decode_info)?
		match infos {
			[info] => Ok(info)
			[] => Err("deps must include an npm_package target (it provides ${provider_name})")
			_ => Err("deps must include exactly one npm_package target, found ${infos.len().to_str()}")
		}
	}
}

provider_name : Str
provider_name = "NpmPackageInfo"

decode_info : Provider -> Try(Npm.PackageInfo, [Malformed])
decode_info = |p|
	match (Target.provider_field(p, "tarball"), Target.provider_field(p, "package_name"), Target.provider_field(p, "policy"), Target.provider_field(p, "publish_files")) {
		(Ok(String(tarball)), Ok(String(package_name)), Ok(String(policy)), Ok(Depset(publish_files))) => Ok({ tarball, package_name, policy, publish_files })
		_ => Err(Malformed)
	}

expect {
	info = { tarball: "dist/libs/ts/result/mimiskelda-result.tgz", package_name: "@mimiskelda/result", policy: "policy/npm.ts", publish_files: 1 }
	packaged = |label| { label, providers: [Target.default_info(1), Npm.provider(info)] }
	library = { label: "//a:lib", providers: [Target.default_info(2)] }
	malformed = { label: "//a:bad", providers: [{ name: "NpmPackageInfo", fields: [{ key: "tarball", value: String("x.tgz") }] }] }
	from = |deps| Npm.from_deps({ ..Rule.blank_input, deps })
	(from([library, packaged("//a:package")]) == Ok(info))
		and (from([library]) == Err("deps must include an npm_package target (it provides NpmPackageInfo)"))
		and (from([packaged("//a:package"), packaged("//b:package")]) == Err("deps must include exactly one npm_package target, found 2"))
		and (from([malformed]) == Err("dep //a:bad has a malformed NpmPackageInfo provider"))
}
