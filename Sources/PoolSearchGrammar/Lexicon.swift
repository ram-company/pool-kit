import Foundation

/// Word lists, all folded (see `fold`). English, German and Russian.
enum Lexicon {
    static let mediaNouns: Set<String> = [
        "photos", "photo", "pics", "pic", "pictures", "picture", "images", "image", "shots", "shot", "snaps", "fotos", "foto", "bilder", "bild",
        "aufnahmen", "фото", "фотки", "фотка", "фотографии", "фотография", "фоток", "снимки", "снимок", "картинки",
    ]
    /// Words that ask for something rather than describe it: dropped from the visual text once a filter applies.
    static let commandFillers: Set<String> = ["show", "find", "search", "get", "give", "zeig", "zeige", "such", "suche", "finde", "покажи", "найди", "найти", "покажите"]
    static let stop: Set<String> = [
        "a", "an", "the", "of", "from", "in", "at", "on", "with", "and", "or", "to", "for", "during", "my", "our", "me", "some", "all", "any", "but", "by", "near", "around", "into", "w/", "&", "+",
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "im", "am", "vom", "von", "aus", "mit", "und", "oder", "bei", "nach", "zum", "zur", "in", "meine", "meinem", "meinen", "mein", "mir", "mich", "alle",
        "в", "во", "на", "с", "со", "из", "и", "или", "от", "по", "за", "к", "у", "мои", "мой", "моя", "мне", "меня", "все",
    ]
    static let articles: Set<String> = ["a", "an", "the", "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem"]
    static let conjunctions: Set<String> = ["and", "or", "und", "oder", "и", "или", "&", "+", ","]
    static let orWords: Set<String> = ["or", "oder", "или"]

    // MARK: Places and people

    /// Being somewhere: the photo was taken there.
    static let locativeCues: Set<String> = ["in", "at", "near", "around", "im", "bei", "am", "um", "в", "во", "на", "под"]
    /// Coming from somewhere: a photo from there, or a thing from there photographed elsewhere.
    static let originCues: Set<String> = ["from", "aus", "von", "vom", "из", "изо"]
    /// Going somewhere: the photo is usually taken before leaving.
    static let directionCues: Set<String> = ["to", "nach", "into", "towards", "toward"]
    static let motionNouns: Set<String> = ["trip", "flight", "flights", "ticket", "tickets", "journey", "drive", "train", "bus", "way", "move", "moving", "road", "visa", "boarding",
                                            "reise", "flug", "fahrt", "zug", "ticket", "поездка", "поездку", "билет", "билеты", "рейс", "дорога", "путь", "перелет", "переезд", "виза"]
    static let personCues: Set<String> = ["with", "w/", "mit", "с", "со", "together"]
    static let ofCues: Set<String> = ["of", "von", "vom"]
    static let meWords: Set<String> = ["me", "myself", "ich", "mich", "mir", "я", "меня", "мной", "мне", "мы"]
    static let meCommandVerbs: Set<String> = ["show", "find", "give", "send", "get", "tell", "help", "zeig", "zeige", "gib", "schick", "покажи", "найди", "дай", "пришли"]

    /// Ordinary words that are also names of places or people: never applied without asking ("kids in bath").
    static let wordHomonyms: Set<String> = [
        "nice", "reading", "bath", "split", "turkey", "mobile", "georgia", "orange", "normal", "deal", "wells", "sale", "rye", "battle", "eagle", "march", "may", "china",
        "jersey", "panama", "java", "cologne", "bologna", "champagne", "lima", "derby", "buffalo", "temple", "sandwich", "hope", "independence", "liberty", "enterprise",
        "mars", "venus", "eden", "paradise", "hull", "magnet", "rugby", "chester", "essen", "halle", "hof", "bad", "weil", "zell", "lauf", "wedding", "mir", "мир", "вена",
        "орел", "рима", "grace", "june", "april", "august", "rose", "joy", "faith", "bill", "will", "art", "pat", "sue", "ray", "rob", "jack", "frank", "rich", "penny",
        "ruby", "amber", "holly", "ivy", "lily", "daisy", "dawn", "summer", "autumn", "winter", "sky", "river", "angel", "buddy", "lucky", "rocky", "coco", "pepper",
        "ginger", "honey", "bean", "bear", "sunny", "sandy", "misty", "shadow", "tiger", "princess", "chase", "guy", "jan", "mark", "max", "мая", "victoria",
    ]
    /// Names that also name famous people or other places ("Paris Hilton", "Jordan" the person): certain only
    /// capitalised after a strong cue ("in Paris", "with Max"); otherwise a suggestion.
    static let nameHomonyms: Set<String> = [
        "paris", "sydney", "jordan", "florence", "austin", "dallas", "chelsea", "kent", "phoenix", "troy", "athens", "sparta", "bristol", "darwin", "york", "lincoln",
        "jackson", "madison", "washington", "columbia", "cuba", "chile", "guinea", "vienna", "rom", "max", "макс", "пушкин", "королев", "batman",
    ]

    // MARK: Kinds

    static let videoPlural: Set<String> = ["videos", "vids", "видео", "videoclips", "видосы", "видосики", "ролики"]
    static let videoSingular: Set<String> = ["video", "clip", "vid", "видос", "ролик"]
    static let screenshotWords: Set<String> = ["screenshots", "screenshot", "screenies", "screencaps", "screencap", "bildschirmfotos", "bildschirmfoto", "скриншоты", "скриншот", "скриншотов", "скрины", "скрин", "скринов", "скриншотами", "скринами"]
    static let afterVideoSingular: Set<String> = ["of", "from", "with", "at", "in", "on", "von", "vom", "mit", "aus", "с", "со", "из", "где"]
    /// A kind or style word followed by one of these is the thing in the picture, not the media.
    static let subjectFollowers: Set<String> = ["button", "buttons", "icon", "icons", "tool", "shortcut", "setting", "settings", "app", "tutorial", "guide", "key", "game", "games", "call",
                                                 "calls", "doorbell", "camera", "player", "editor", "lens", "filter", "replay", "pipe", "card", "taste", "frame", "frames", "wallpaper", "protector"]

    // MARK: Favourites, sort

    static let favoriteWords: Set<String> = ["favorites", "favourites", "faves", "favs", "favorited", "favourited", "favoriten", "избранное", "избранные", "избранного", "избранном", "избранных"]
    static let favoriteAdjectives: Set<String> = ["favorite", "favourite", "fav", "fave", "liebsten", "любимые", "любимых"]
    static let favoriteCompounds: Set<String> = ["lieblingsfotos", "lieblingsbilder", "lieblingsvideos"]
    static let favoriteObjects: Set<String> = ["bar", "list", "folder", "playlist", "tab", "button", "icon", "menu", "page"]
    static let sortNewest: [[String]] = [["most", "recent"], ["latest"], ["newest"], ["recent"], ["neueste"], ["neuesten"], ["aktuellste"], ["aktuellsten"], ["последние"], ["самые", "новые"], ["свежие"]]
    static let sortOldest: [[String]] = [["oldest"], ["earliest"], ["alteste"], ["altesten"], ["самые", "старые"]]

    // MARK: Text in the photo

    static let strongTextCues: [[String]] = [
        ["with", "the", "text"], ["with", "text"], ["with", "the", "words"], ["with", "the", "word"], ["with", "the", "writing"], ["that", "says"], ["which", "says"], ["that", "reads"],
        ["mit", "der", "aufschrift"], ["mit", "aufschrift"], ["mit", "dem", "text"], ["mit", "dem", "wort"], ["mit", "den", "worten"], ["auf", "dem", "steht"], ["wo", "steht"],
        ["с", "надписью"], ["с", "текстом"], ["со", "словом"], ["со", "словами"], ["где", "написано"],
    ]
    static let weakTextCues: [[String]] = [["saying"], ["says"], ["reads"], ["written"], ["labeled"], ["labelled"], ["text"], ["steht"], ["написано"], ["надпись"], ["aufschrift"], ["the", "word"]]

    // MARK: Negation

    static let strongNegators: [[String]] = [["but", "not"], ["except"], ["excluding"], ["aber", "nicht"], ["außer"], ["ausser"], ["кроме"], ["но", "не"], ["with", "no"], ["without", "any"]]
    static let containingNegators: [[String]] = [["without"], ["w/o"], ["ohne"], ["без"]]
    static let weakNegators: [[String]] = [["not"], ["no"], ["nicht"], ["kein"], ["keine"], ["keinen"], ["keiner"], ["keinem"], ["не"], ["нет"], ["ни"]]
    /// "without X" applies by itself only for things a person commonly wants out of a picture.
    static let removableThings: Set<String> = ["people", "persons", "person", "crowd", "crowds", "tourists", "cars", "car", "kids", "children", "faces", "me", "text", "watermark", "watermarks",
                                                "menschen", "leute", "personen", "touristen", "autos", "kinder", "людей", "люди", "машин", "детей", "туристов", "толпы"]
    static let signNouns: Set<String> = ["sign", "signs", "sticker", "stickers", "shirt", "mug", "poster", "schild", "aufkleber", "знак", "табличка", "наклейка"]

    // MARK: Categories

    static let categories: [(String, [String])] = [
        ("receipt", ["receipt", "receipts", "quittung", "quittungen", "beleg", "belege", "kassenbon", "kassenbons", "kassenzettel", "чек", "чеки", "чеков", "чеками"]),
        ("document", ["document", "documents", "docs", "dokument", "dokumente", "unterlagen", "документ", "документы", "документов"]),
        ("ticket", ["ticket", "tickets", "boarding", "bordkarte", "bordkarten", "билет", "билеты", "билетов", "посадочный"]),
        ("menu", ["menu", "menus", "speisekarte", "speisekarten", "меню"]),
        ("whiteboard", ["whiteboard", "whiteboards", "доска", "доске"]),
        ("meme", ["meme", "memes", "мем", "мемы", "мемов", "мемасы"]),
        ("food", ["food", "essen", "еда", "еду", "еды"]),
        ("pet", ["pet", "pets", "haustier", "haustiere", "питомец", "питомцы", "питомца"]),
        ("qr_code", ["qr"]),
        ("handwriting", ["handwriting", "handwritten", "handschrift", "почерк"]),
    ]
}
