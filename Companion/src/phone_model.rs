//! Build 85: what iOS calls a model, such as `iPhone18,2`, as its name and the shape of its front. The window draws the
//! phone from the shape (drawings of our own). Every iPhone that runs iOS 18 or later stands here; one that comes later
//! is "iPhone" with a plain front until it is added.

/// The front of a phone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
    Island,
    Notch,
    /// A home button.
    Home,
    /// Not known.
    Plain,
}

impl Shape {
    pub fn word(self) -> &'static str {
        match self {
            Shape::Island => "island",
            Shape::Notch => "notch",
            Shape::Home => "home",
            Shape::Plain => "plain",
        }
    }
}

const TABLE: &[(&str, &str, Shape)] = &[
    ("iPhone11,2", "iPhone XS", Shape::Notch),
    ("iPhone11,4", "iPhone XS Max", Shape::Notch),
    ("iPhone11,6", "iPhone XS Max", Shape::Notch),
    ("iPhone11,8", "iPhone XR", Shape::Notch),
    ("iPhone12,1", "iPhone 11", Shape::Notch),
    ("iPhone12,3", "iPhone 11 Pro", Shape::Notch),
    ("iPhone12,5", "iPhone 11 Pro Max", Shape::Notch),
    ("iPhone12,8", "iPhone SE (2nd generation)", Shape::Home),
    ("iPhone13,1", "iPhone 12 mini", Shape::Notch),
    ("iPhone13,2", "iPhone 12", Shape::Notch),
    ("iPhone13,3", "iPhone 12 Pro", Shape::Notch),
    ("iPhone13,4", "iPhone 12 Pro Max", Shape::Notch),
    ("iPhone14,2", "iPhone 13 Pro", Shape::Notch),
    ("iPhone14,3", "iPhone 13 Pro Max", Shape::Notch),
    ("iPhone14,4", "iPhone 13 mini", Shape::Notch),
    ("iPhone14,5", "iPhone 13", Shape::Notch),
    ("iPhone14,6", "iPhone SE (3rd generation)", Shape::Home),
    ("iPhone14,7", "iPhone 14", Shape::Notch),
    ("iPhone14,8", "iPhone 14 Plus", Shape::Notch),
    ("iPhone15,2", "iPhone 14 Pro", Shape::Island),
    ("iPhone15,3", "iPhone 14 Pro Max", Shape::Island),
    ("iPhone15,4", "iPhone 15", Shape::Island),
    ("iPhone15,5", "iPhone 15 Plus", Shape::Island),
    ("iPhone16,1", "iPhone 15 Pro", Shape::Island),
    ("iPhone16,2", "iPhone 15 Pro Max", Shape::Island),
    ("iPhone17,1", "iPhone 16 Pro", Shape::Island),
    ("iPhone17,2", "iPhone 16 Pro Max", Shape::Island),
    ("iPhone17,3", "iPhone 16", Shape::Island),
    ("iPhone17,4", "iPhone 16 Plus", Shape::Island),
    ("iPhone17,5", "iPhone 16e", Shape::Notch),
    ("iPhone18,1", "iPhone 17 Pro", Shape::Island),
    ("iPhone18,2", "iPhone 17 Pro Max", Shape::Island),
    ("iPhone18,3", "iPhone 17", Shape::Island),
    ("iPhone18,4", "iPhone Air", Shape::Island),
    ("iPhone18,5", "iPhone 17e", Shape::Notch),
    ("iPhone19,2", "iPhone 18 Pro", Shape::Island),
    ("iPhone19,3", "iPhone 18 Pro Max", Shape::Island),
    ("iPhone19,4", "iPhone Duo", Shape::Island),
    ("iPhone19,7", "iPhone 18 Pro Max", Shape::Island),
];

/// The name to show and the shape to draw. `system` and `model` are what the phone says of itself: an iPhone gives its
/// number, any other phone the name its maker gave it.
pub fn known(system: &str, model: &str) -> (String, Shape) {
    if system != "ios" {
        // The maker's own word, already cleaned by the caller.
        return (if model.is_empty() { "Phone".to_string() } else { model.to_string() }, Shape::Plain);
    }
    match TABLE.iter().find(|(id, _, _)| *id == model) {
        Some((_, name, shape)) => ((*name).to_string(), *shape),
        None if model.starts_with("iPad") => ("iPad".to_string(), Shape::Plain),
        None => ("iPhone".to_string(), Shape::Plain),
    }
}

/// The size on the box, in GB, for the size that iOS says can be used. None when it is larger than any.
pub fn box_size_gb(total: u64) -> Option<u64> {
    // iOS counts 1000 bytes to a KB, as the box does, and gives a little less than the box says.
    (total > 0).then(|| [16, 32, 64, 128, 256, 512, 1000, 2000, 4000].into_iter().find(|gb| total <= gb * 1_000_000_000 * 103 / 100))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn b85_no_model_stands_twice_and_every_iphone_with_ios_18_is_there() {
        for (i, (id, name, _)) in TABLE.iter().enumerate() {
            assert!(!TABLE[..i].iter().any(|(other, _, _)| other == id), "{id} twice");
            assert!(name.starts_with("iPhone "), "{id}");
            let (family, number) = id.strip_prefix("iPhone").unwrap().split_once(',').unwrap();
            assert!(family.parse::<u32>().unwrap() >= 11 && number.parse::<u32>().is_ok(), "{id}");
        }
        // Each family from the XS to the newest one, so none was left out.
        for (family, models) in [(11, 4), (12, 4), (13, 4), (14, 7), (15, 4), (16, 2), (17, 5), (18, 5), (19, 4)] {
            let there = TABLE.iter().filter(|(id, _, _)| id.starts_with(&format!("iPhone{family},"))).count();
            assert_eq!(there, models, "iPhone{family}");
        }
        assert_eq!(TABLE.len(), 39);
    }

    #[test]
    fn b85_a_model_has_its_name_and_its_shape() {
        assert_eq!(known("ios", "iPhone18,2"), ("iPhone 17 Pro Max".into(), Shape::Island));
        assert_eq!(known("ios", "iPhone14,7"), ("iPhone 14".into(), Shape::Notch));
        assert_eq!(known("ios", "iPhone17,5"), ("iPhone 16e".into(), Shape::Notch));
        assert_eq!(known("ios", "iPhone14,6"), ("iPhone SE (3rd generation)".into(), Shape::Home));
        // Not in the table yet, not said, and a phone of another kind.
        assert_eq!(known("ios", "iPhone42,1"), ("iPhone".into(), Shape::Plain));
        assert_eq!(known("ios", ""), ("iPhone".into(), Shape::Plain));
        assert_eq!(known("ios", "iPhone1"), ("iPhone".into(), Shape::Plain));
        assert_eq!(known("android", "Example One"), ("Example One".into(), Shape::Plain));
        assert_eq!(known("something", ""), ("Phone".into(), Shape::Plain));
    }

    #[test]
    fn b85_the_size_is_the_one_on_the_box() {
        for (total, gb) in [(63_966_404_608u64, 64), (127_881_465_856, 128), (255_983_177_728, 256), (511_792_971_776, 512),
                            (994_662_584_320, 1000), (1_995_218_165_760, 2000), (256_000_000_000, 256), (119_100_000_000, 128)] {
            assert_eq!(box_size_gb(total), Some(gb), "{total}");
        }
        assert_eq!(box_size_gb(0), None);
        assert_eq!(box_size_gb(u64::MAX / 200), None);
    }
}
