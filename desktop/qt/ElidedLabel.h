#pragma once

#include <QLabel>
#include <QPainter>
#include <QStyle>

// Keep the full device name available to accessibility and the tooltip at every width.
class ElidedLabel final : public QLabel {
public:
    explicit ElidedLabel(const QString &name = {}) {
        setTextFormat(Qt::PlainText);
        setMinimumWidth(1);
        setName(name);
    }

    void setName(const QString &name) {
        setText(name);
        setToolTip(name);
        setAccessibleName(name);
    }

protected:
    void paintEvent(QPaintEvent *) override {
        QPainter painter(this);
        const auto bounds = contentsRect();
        const auto visible = fontMetrics().elidedText(text(), Qt::ElideRight, bounds.width());
        style()->drawItemText(&painter, bounds, alignment() | Qt::TextSingleLine,
                              palette(), isEnabled(), visible, foregroundRole());
    }
};
