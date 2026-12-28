import Foundation

/// Maps Murmur's dictation language codes onto the codes each cloud provider accepts.
/// Unsupported languages return nil so the provider detects the language itself.
enum CloudLanguages {
    static func code(_ language: String?, for provider: CloudProvider, model: String) -> String? {
        guard let language = language?.lowercased(), !language.isEmpty else { return nil }
        switch provider {
        case .groq, .deepinfra, .together:
            return whisperLarge[language]
        case .openai:
            return openAI[language]
        case .deepgram:
            return model == "nova-3" ? deepgramNova3[language] : whisper[language]
        case .assemblyai:
            return assemblyAI[language]
        case .elevenlabs:
            return elevenLabs[language]
        case .mistral:
            return mistral[language]
        case .xai:
            return xai[language]
        case .soniox:
            return soniox[language]
        case .gladia:
            return model == "solaria-3" ? gladiaSolaria3[language] : gladia[language]
        case .speechmatics:
            return speechmatics[language]
        case .gemini:
            return gemini[language]
        }
    }

    private static func identity(_ codes: String, overrides: [String: String] = [:]) -> [String: String] {
        var map: [String: String] = [:]
        for code in codes.split(whereSeparator: \.isWhitespace) {
            map[String(code)] = String(code)
        }
        map.merge(overrides) { _, new in new }
        return map
    }

    private static func pairs(_ entries: String) -> [String: String] {
        var map: [String: String] = [:]
        for entry in entries.split(whereSeparator: \.isWhitespace) {
            let parts = entry.split(separator: ":")
            map[String(parts[0])] = String(parts[1])
        }
        return map
    }

    private static let whisperCodes = """
    en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur hr bg lt \
    la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk sq sw gl mr pa si km sn yo so af oc \
    ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su
    """

    static let whisper = identity(whisperCodes)
    static let whisperLarge = identity(whisperCodes, overrides: ["yue": "yue"])
    static let assemblyAI = identity(whisperCodes, overrides: ["yue": "yue"])
    static let gladia = identity(whisperCodes)
    static let gladiaSolaria3 = identity("""
    ar as bn yue zh cs da nl en tl fi fr de el gu he hi hu id it ja kn ko mk ms ml mr ne no fa pl pt pa ro ru \
    es sv ta te th tr ur vi
    """)

    static let openAI: [String: String] = {
        var map = identity(whisperCodes, overrides: ["jw": "jv", "yue": "yue"])
        map["haw"] = nil
        return map
    }()

    static let deepgramNova3 = identity("""
    af am ar as az be bg bn bs ca cs cy da de el en es et eu fa fi fr gl gu ha he hi hr hu hy id is it ja \
    ka kk kn ko lt lv mk ml mn mr ms ne nl no pa pl ps pt ro ru sd si sk sl sq sr sv sw ta te th tl tr uk \
    ur uz vi zh
    """, overrides: ["yue": "zh-HK"])

    static let mistral = identity("""
    ar bn bg my yue ca zh cs da nl en et tl fi fr de el gu hi hu is id it ja kn km ko lv lt lb mk ms ml mt \
    mr no fa pl pt pa ro ru sr sk sl es sv ta te th tr uk vi
    """)

    static let xai = identity("""
    ar bs bg yue ca zh hr cs da nl en fi fr de el hi hu id it ja ko mk ms fa pl pt ro ru sk es sv th tr uk ur vi
    """, overrides: ["no": "nb", "tl": "fil"])

    static let soniox = identity("""
    af sq ar az eu be bn bs bg ca zh hr cs da nl en et fi fr gl de el gu he hi hu is id it ja kn kk ko lv \
    lt mk ms ml mr no fa pl pt pa ro ru sr sk sl es su sw sv tl ta te th tr uk ur uz vi cy
    """)

    static let speechmatics = identity("""
    ar ba be bg bn ca cs cy da de el en es et eu fa fi fr gl he hi hr hu id it ja ko lt lv mn mr ms mt nl \
    no pl pt ro ru sk sl sv sw ta th tl tr uk ur vi yue
    """, overrides: ["zh": "cmn"])

    static let elevenLabs = pairs("""
    en:eng zh:zho de:deu es:spa ru:rus ko:kor fr:fra ja:jpn pt:por tr:tur pl:pol ca:cat nl:nld ar:ara \
    sv:swe it:ita id:ind hi:hin fi:fin vi:vie he:heb uk:ukr el:ell ms:msa cs:ces ro:ron da:dan hu:hun \
    ta:tam no:nor th:tha ur:urd hr:hrv bg:bul lt:lit mi:mri ml:mal cy:cym sk:slk te:tel fa:fas lv:lav \
    bn:ben sr:srp az:aze sl:slv kn:kan et:est mk:mkd is:isl hy:hye ne:nep mn:mon bs:bos kk:kaz sw:swa \
    gl:glg mr:mar pa:pan si:sin km:khm sn:sna yo:yor so:som af:afr oc:oci ka:kat be:bel tg:tgk sd:snd \
    gu:guj am:amh lo:lao uz:uzb ps:pus mt:mlt lb:ltz my:mya tl:fil as:asm ln:lin ha:hau jw:jav yue:yue
    """)

    static let gemini = pairs("""
    en:en-US zh:cmn-Hans-CN de:de-DE es:es-419 ru:ru-RU ko:ko-KR fr:fr-FR ja:ja-JP pt:pt-BR tr:tr-TR \
    pl:pl-PL ca:ca-ES nl:nl-NL ar:ar-EG sv:sv-SE it:it-IT id:id-ID hi:hi-IN fi:fi-FI vi:vi-VN he:he-IL \
    uk:uk-UA el:el-GR ms:ms-MY cs:cs-CZ ro:ro-RO da:da-DK hu:hu-HU no:nb-NO th:th-TH hr:hr-HR bg:bg-BG \
    lt:lt-LT ml:ml-IN sk:sk-SK te:te-IN fa:fa-IR lv:lv-LV bn:bn-BD sr:sr-RS az:az-AZ sl:sl-SI kn:kn-IN \
    et:et-EE mk:mk-MK is:is-IS hy:hy-AM ne:ne-NP mn:mn-MN bs:bs-BA kk:kk-KZ sw:sw-KE gl:gl-ES mr:mr-IN \
    pa:pa-IN km:km-KH af:af-ZA ka:ka-GE be:be-BY tg:tg-TJ sd:sd-Arab-IN gu:gu-IN am:am-ET uz:uz-UZ \
    mt:mt-MT my:my-MM tl:fil-PH as:as-IN ln:ln-CD ha:ha-NG jw:jv-ID yue:yue-Hant-HK
    """)
}
