
import Rule exposing [Input, Output, Provider]
import Target

Release :: [].{

	AssetInfo : { path : Str, version_file : Str }

	provider : AssetInfo -> Provider
	provider = |info| {
		name: provider_name,
		fields: [{ key: "path", value: String(info.path) }, { key: "version_file", value: String(info.version_file) }],
	}

	add_provider : Output, AssetInfo -> Output
	add_provider = |out, info| { ..out, providers: out.providers.append(Release.provider(info)) }

	from_deps : Input -> Try(AssetInfo, Str)
	from_deps = |input| {
		infos = Target.dep_providers(input, provider_name, decode_info)?
		match infos {
			[info] => Ok(info)
			[] => Err("deps must include a release_asset target (it provides ${provider_name})")
			_ => Err("deps must include exactly one release_asset target, found ${infos.len().to_str()}")
		}
	}
}

provider_name : Str
provider_name = "ReleaseAssetInfo"

decode_info : Provider -> Try(Release.AssetInfo, [Malformed])
decode_info = |p|
	match (Target.provider_field(p, "path"), Target.provider_field(p, "version_file")) {
		(Ok(String(path)), Ok(String(version_file))) if !path.is_empty() => Ok({ path, version_file })
		_ => Err(Malformed)
	}

expect {
	info = { path: "dist/release-assets/regent-linux-x64", version_file: "dist/release-assets/regent-linux-x64.version" }
	staged = |label| { label, providers: [Target.default_info(1), Release.provider(info)] }
	library = { label: "//a:lib", providers: [Target.default_info(2)] }
	marker = { label: "//a:old", providers: [{ name: "ReleaseAssetInfo", fields: [] }] }
	from = |deps| Release.from_deps({ ..Rule.blank_input, deps })
	(from([library, staged("//a:release-asset")]) == Ok(info))
		and (from([library]) == Err("deps must include a release_asset target (it provides ReleaseAssetInfo)"))
		and (from([staged("//a:one"), staged("//b:two")]) == Err("deps must include exactly one release_asset target, found 2"))
		and (from([marker]) == Err("dep //a:old has a malformed ReleaseAssetInfo provider"))
}
