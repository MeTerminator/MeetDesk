//! A portal authorizes the stream and input. Only the compositor can move it.
mod gnome;
mod kde;

use super::Direction;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

// Align with a real edge even on a staggered desktop. Translate the other
// screens as a group so the compositor's top-left origin remains (0, 0).
fn arrange(
    monitors: &[Rect],
    target: usize,
    direction: Direction,
) -> Result<Vec<(i32, i32)>, String> {
    const INVALID: &str = "无法确认当前显示器布局";
    let panel = monitors.get(target).ok_or(INVALID)?;
    if monitors.iter().any(|r| r.width <= 0 || r.height <= 0) {
        return Err(INVALID.into());
    }
    let others = monitors
        .iter()
        .enumerate()
        .filter_map(|(i, r)| (i != target).then_some(r));
    let (edge, offset) = others
        .map(|r| {
            let (x, y) = (i64::from(r.x), i64::from(r.y));
            match direction {
                Direction::Left => (x - i64::from(panel.width), y),
                Direction::Right => (-(x + i64::from(r.width)), y),
                Direction::Above => (y - i64::from(panel.height), x),
                Direction::Below => (-(y + i64::from(r.height)), x),
            }
        })
        .min()
        .ok_or(INVALID)?;
    let mut positions: Vec<_> = monitors
        .iter()
        .map(|r| (i64::from(r.x), i64::from(r.y)))
        .collect();
    positions[target] = match direction {
        Direction::Left => (edge, offset),
        Direction::Right => (-edge, offset),
        Direction::Above => (offset, edge),
        Direction::Below => (offset, -edge),
    };
    let left = positions.iter().map(|p| p.0).min().ok_or(INVALID)?;
    let top = positions.iter().map(|p| p.1).min().ok_or(INVALID)?;
    positions
        .into_iter()
        .zip(monitors)
        .map(|((x, y), r)| {
            let x = i32::try_from(x - left).map_err(|_| INVALID)?;
            let y = i32::try_from(y - top).map_err(|_| INVALID)?;
            x.checked_add(r.width).ok_or(INVALID)?;
            y.checked_add(r.height).ok_or(INVALID)?;
            Ok((x, y))
        })
        .collect()
}

pub(crate) struct Layout(Backend);

enum Backend {
    Gnome(gnome::Gnome),
    Kde(kde::Kde),
}

impl Layout {
    pub(crate) fn snapshot() -> Option<Self> {
        gnome::Gnome::snapshot()
            .map(Backend::Gnome)
            .or_else(|| kde::Kde::snapshot().map(Backend::Kde))
            .map(Self)
    }

    pub(crate) fn bind(
        &mut self,
        pixels: (i32, i32),
        logical: Option<(i32, i32)>,
        mapping: Option<&str>,
        region: Option<Rect>,
    ) -> Result<(), String> {
        match &mut self.0 {
            Backend::Gnome(gnome) => gnome.bind(pixels, region),
            Backend::Kde(kde) => kde.bind(pixels, logical, mapping),
        }
    }

    // Mutter replaces the libei region after a move. Stream-relative
    // NotifyPointerMotionAbsolute clients do not need this offset.
    pub(crate) fn move_to(
        &mut self,
        direction: Direction,
        region: Option<Rect>,
    ) -> Result<Option<Rect>, String> {
        match &mut self.0 {
            Backend::Gnome(gnome) => gnome.move_to(direction, region).map(Some),
            Backend::Kde(kde) => kde.move_to(direction).map(|()| None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switches_across_outer_edges_without_drifting_or_separating_screens() {
        let mut desktop = [
            Rect {
                x: 0,
                y: 320,
                width: 1280,
                height: 800,
            },
            Rect {
                x: 1280,
                y: 0,
                width: 960,
                height: 1080,
            },
            Rect {
                x: 2240,
                y: 0,
                width: 1920,
                height: 1080,
            },
        ];
        for (direction, expected) in [
            (Direction::Left, [(1920, 320), (3200, 0), (0, 320)]),
            (Direction::Above, [(0, 1400), (1280, 1080), (1280, 0)]),
            (Direction::Below, [(0, 320), (1280, 0), (0, 1120)]),
            (Direction::Right, [(0, 320), (1280, 0), (2240, 0)]),
        ] {
            let positions = arrange(&desktop, 2, direction).unwrap();
            assert_eq!(positions, expected);
            for (r, (x, y)) in desktop.iter_mut().zip(positions) {
                (r.x, r.y) = (x, y);
            }
        }
        assert!(arrange(&desktop[..1], 0, Direction::Right).is_err());
    }
}
