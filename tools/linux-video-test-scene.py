#!/usr/bin/env python3
"""Full-screen motion workload for MeetDesk display tests (PyQt6 and NumPy)."""
import time

import numpy as np
from PyQt6.QtCore import Qt, QTimer
from PyQt6.QtGui import QColor, QFont, QImage, QPainter
from PyQt6.QtWidgets import QApplication, QWidget


class Scene(QWidget):
    def __init__(self):
        super().__init__()
        self.frames = 0
        self.clicks = 0
        self.last_count = 0
        self.last_report = time.monotonic()
        self.layers = []
        rng = np.random.default_rng(42)
        for size in (320, 160, 96):
            pixels = rng.integers(0, 256, (size, size, 4), dtype=np.uint8)
            pixels[:, :, 3] = 255
            image = QImage(pixels.data, size, size, size * 4, QImage.Format.Format_RGB32)
            self.layers.append(image.scaled(
                2304, 1344, Qt.AspectRatioMode.IgnoreAspectRatio,
                Qt.TransformationMode.SmoothTransformation,
            ))
        self.timer = QTimer(self)
        self.timer.setTimerType(Qt.TimerType.PreciseTimer)
        self.timer.timeout.connect(self.update)
        self.timer.start(12)

    def paintEvent(self, event):
        self.frames += 1
        width, height = self.width(), self.height()
        painter = QPainter(self)
        for i, image in enumerate(self.layers):
            x = self.frames * (i + 4) % max(1, image.width() - width)
            y = self.frames * (i + 1) % max(1, image.height() - height // 3)
            top, bottom = height * i // 3, height * (i + 1) // 3
            painter.drawImage(0, top, image, x, y, width, bottom - top)
        painter.fillRect(0, height // 3, width, height // 3, QColor(20, 35, 50, 210))
        painter.setPen(Qt.GlobalColor.white)
        painter.setFont(QFont("sans-serif", 25))
        painter.drawText(25, height // 2,
                         f"{QApplication.platformName()}   frame {self.frames}   clicks {self.clicks}")
        now = time.monotonic()
        if now - self.last_report >= 2:
            rate = (self.frames - self.last_count) / (now - self.last_report)
            print(f"paint {rate:.1f} FPS, frame {self.frames}, clicks {self.clicks}", flush=True)
            self.last_report, self.last_count = now, self.frames

    def mousePressEvent(self, event):
        self.clicks += 1


if __name__ == "__main__":
    app = QApplication([])
    scene = Scene()
    scene.setGeometry(app.primaryScreen().geometry())
    scene.showFullScreen()
    app.exec()
