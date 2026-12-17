import Foundation

private extension ProfileAvatarCatalog.Category {
    init(id: String, label: LocalizedStringResource, presets: [ProfileAvatarCatalog.Preset]) {
        self.init(id: id, label: AppLanguage.string(label), presets: presets)
    }
}

private extension ProfileAvatarCatalog.Preset {
    init(id: String, label: LocalizedStringResource) {
        self.init(id: id, label: AppLanguage.string(label), url: "/profile-avatars/\(id).png")
    }
}

extension ProfileAvatarCatalog {
    /// Servers that accept farm avatars but predate the catalog use this list.
    /// Resolve the labels each time so a language change reaches the fallback.
    static var legacyCategories: [Category] {
        [
            Category(id: "animals", label: .profilesFarmAnimals, presets: [
                Preset(id: "farm-cow", label: .profilesFarmCow),
                Preset(id: "farm-hen", label: .profilesFarmHen),
                Preset(id: "farm-pig", label: .profilesFarmPig),
                Preset(id: "farm-sheep", label: .profilesFarmSheep),
                Preset(id: "farm-horse", label: .profilesFarmHorse),
                Preset(id: "farm-sheepdog", label: .profilesFarmSheepdog),
                Preset(id: "farm-cat", label: .profilesFarmCat),
                Preset(id: "farm-duck", label: .profilesFarmDuck),
                Preset(id: "farm-goat", label: .profilesFarmGoat),
                Preset(id: "farm-donkey", label: .profilesFarmDonkey),
                Preset(id: "farm-rabbit", label: .profilesFarmRabbit),
                Preset(id: "farm-alpaca", label: .profilesFarmAlpaca),
            ]),
            Category(id: "farmers", label: .profilesFarmFarmers, presets: [
                Preset(id: "farm-bea", label: .profilesFarmBea),
                Preset(id: "farm-otis", label: .profilesFarmOtis),
                Preset(id: "farm-june", label: .profilesFarmJune),
                Preset(id: "farm-kit", label: .profilesFarmKit),
                Preset(id: "farm-dev", label: .profilesFarmDev),
                Preset(id: "farm-rosa", label: .profilesFarmRosa),
                Preset(id: "farm-max", label: .profilesFarmMax),
                Preset(id: "farm-malik", label: .profilesFarmMalik),
                Preset(id: "farm-hana", label: .profilesFarmHana),
                Preset(id: "farm-samir", label: .profilesFarmSamir),
                Preset(id: "farm-lou", label: .profilesFarmLou),
                Preset(id: "farm-amina", label: .profilesFarmAmina),
                Preset(id: "farm-tala", label: .profilesFarmTala),
                Preset(id: "farm-luis", label: .profilesFarmLuis),
                Preset(id: "farm-mei", label: .profilesFarmMei),
                Preset(id: "farm-arun", label: .profilesFarmArun),
            ]),
            Category(id: "harvest", label: .profilesFarmHarvest, presets: [
                Preset(id: "farm-corn", label: .profilesFarmCorn),
                Preset(id: "farm-pumpkin", label: .profilesFarmPumpkin),
                Preset(id: "farm-apple", label: .profilesFarmApple),
                Preset(id: "farm-carrot", label: .profilesFarmCarrot),
            ]),
            Category(id: "buildings", label: .profilesFarmBuildings, presets: [
                Preset(id: "farm-barn", label: .profilesFarmBarn),
                Preset(id: "farm-silo", label: .profilesFarmSilo),
                Preset(id: "farm-windmill", label: .profilesFarmWindmill),
                Preset(id: "farm-farmhouse", label: .profilesFarmFarmhouse),
            ]),
            Category(id: "machines", label: .profilesFarmMachines, presets: [
                Preset(id: "farm-tractor", label: .profilesFarmTractor),
                Preset(id: "farm-harvester", label: .profilesFarmHarvester),
                Preset(id: "farm-pickup", label: .profilesFarmPickup),
                Preset(id: "farm-loader", label: .profilesFarmLoader),
            ]),
        ]
    }
}
