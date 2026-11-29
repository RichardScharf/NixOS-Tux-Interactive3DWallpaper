{ config, pkgs, lib, ... }:

let
  defaultWallpaperUrl = "file:///PATH/TO/YOUR/WALLPAPERFILE.html";

  threeJsLib = pkgs.fetchurl {
    url = "https://cdnjs.cloudflare.com/ajax/libs/three.js/r128/three.min.js";
    sha256 = "1qhw5j590xf1q2z9j1dagvxqrakmqwqmsavkdii6hqfrr37bnx4j";
  };

  tuxSvgLib = builtins.fetchurl {
    name = "Tux.svg";
    url = "https://cdn.jsdelivr.net/gh/devicons/devicon@v2.16.0/icons/linux/linux-original.svg";
  };

  cmakeLists = pkgs.writeText "CMakeLists.txt" ''
    cmake_minimum_required(VERSION 3.22)
    project(wallpaperinput LANGUAGES CXX)

    set(CMAKE_CXX_STANDARD 20)
    set(CMAKE_CXX_STANDARD_REQUIRED ON)
    set(CMAKE_AUTOMOC ON)

    find_package(Qt6 REQUIRED COMPONENTS Core Gui Qml Quick DBus)

    add_library(wallpaperinputplugin SHARED wallpaperinput.cpp)
    target_link_libraries(wallpaperinputplugin PRIVATE
        Qt6::Core
        Qt6::Gui
        Qt6::Qml
        Qt6::Quick
        Qt6::DBus
    )
  '';

  wallpaperInputCpp = pkgs.writeText "wallpaperinput.cpp" ''
    #include <QCoreApplication>
    #include <QWindow>
    #include <QScreen>
    #include <QQuickItem>
    #include <QQuickImageProvider>
    #include <QQmlEngine>
    #include <QQmlExtensionPlugin>
    #include <QEvent>
    #include <QMouseEvent>
    #include <QHoverEvent>
    #include <QWheelEvent>
    #include <QDragMoveEvent>
    #include <QTimer>
    #include <QPointer>
    #include <QMutex>
    #include <QMutexLocker>
    #include <QHash>
    #include <QThreadPool>
    #include <QFileSystemWatcher>
    #include <QUrl>
    #include <QFileInfo>
    #include <QDir>
    #include <QFile>
    #include <QDateTime>
    #include <QStandardPaths>
    #include <QCryptographicHash>
    #include <QImage>
    #include <QVariant>
    #include <QVariantMap>
    #include <QDBusConnection>
    #include <QDBusMessage>
    #include <QDBusPendingCall>
    #include <QDBusPendingReply>
    #include <QDBusServiceWatcher>
    #include <QDBusVariant>
    #include <QtMath>
    #include <qqml.h>

    class SnapshotStore {
    public:
        static SnapshotStore *instance() {
            static SnapshotStore store;
            return &store;
        }

        void registerDiskPath(const QString &key, const QString &diskPath) {
            QMutexLocker lock(&m_mutex);
            m_diskPaths.insert(key, diskPath);
        }

        void putMemoryImage(const QString &key, const QImage &img) {
            QMutexLocker lock(&m_mutex);
            m_images.insert(key, img);
        }

        bool hasImageOrDisk(const QString &key, const QString &diskPath) const {
            {
                QMutexLocker lock(&m_mutex);
                if (m_images.contains(key) && !m_images.value(key).isNull()) {
                    return true;
                }
            }
            return !diskPath.isEmpty() && QFileInfo::exists(diskPath) && QFileInfo(diskPath).size() > 0;
        }

        QImage getImage(const QString &key) {
            QString diskPath;
            {
                QMutexLocker lock(&m_mutex);
                auto it = m_images.constFind(key);
                if (it != m_images.constEnd() && !it.value().isNull()) {
                    return it.value();
                }
                diskPath = m_diskPaths.value(key);
            }

            if (diskPath.isEmpty()) {
                const QString cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
                                         + QStringLiteral("/nixos-webgl-wallpaper");
                diskPath = cacheDir + QStringLiteral("/snap_") + key + QStringLiteral(".jpg");
            }

            QImage loaded(diskPath);
            if (!loaded.isNull()) {
                QMutexLocker lock(&m_mutex);
                m_images.insert(key, loaded);
                return loaded;
            }

            QImage empty(1, 1, QImage::Format_ARGB32);
            empty.fill(Qt::transparent);
            return empty;
        }

        void clearMemory() {
            QMutexLocker lock(&m_mutex);
            m_images.clear();
        }

    private:
        SnapshotStore() = default;
        mutable QMutex m_mutex;
        QHash<QString, QImage> m_images;
        QHash<QString, QString> m_diskPaths;
    };

    class WallpaperSnapshotProvider : public QQuickImageProvider {
    public:
        WallpaperSnapshotProvider() : QQuickImageProvider(QQuickImageProvider::Image) {}

        QImage requestImage(const QString &id, QSize *size, const QSize &requestedSize) override {
            Q_UNUSED(requestedSize);
            const QString key = id.section(QLatin1Char('/'), 0, 0);
            QImage img = SnapshotStore::instance()->getImage(key);
            if (size) {
                *size = img.size();
            }
            return img;
        }
    };

    class KWinCursorReceiver : public QObject {
        Q_OBJECT
        Q_CLASSINFO("D-Bus Interface", "org.nixos.WallpaperInput")

    public:
        static KWinCursorReceiver *instance() {
            static KWinCursorReceiver inst;
            return &inst;
        }

        bool powerSaverActive() const { return m_powerSaverActive; }
        bool screenLocked() const { return m_screenLocked; }
        bool systemSleeping() const { return m_systemSleeping; }

        void setScriptPath(const QString &scriptPath) {
            if (!scriptPath.isEmpty()) {
                m_scriptPath = scriptPath;
            }
            initWatchersOnce();
        }

        void updateKWinConsumerCount(int delta) {
            m_activeConsumers = qMax(0, m_activeConsumers + delta);
            m_kwinToggleDebounce.start(300);
        }

        void requestManualReload() {
            Q_EMIT manualReloadRequested();
        }

    public Q_SLOTS:
        Q_SCRIPTABLE void notifyCursor(int globalX, int globalY) {
            Q_EMIT kwinCursorMoved(static_cast<qreal>(globalX), static_cast<qreal>(globalY));
        }

        void onPowerPropertiesChanged(const QString &iface, const QVariantMap &changed, const QStringList &) {
            Q_UNUSED(iface);
            if (changed.contains(QStringLiteral("ActiveProfile"))) {
                updateProfileString(changed.value(QStringLiteral("ActiveProfile")).toString());
            }
        }

        void onScreenSaverActiveChanged(bool locked) {
            if (m_screenLocked != locked) {
                m_screenLocked = locked;
                Q_EMIT screenLockedChanged(m_screenLocked);
            }
        }

        void onPrepareForSleep(bool sleeping) {
            if (m_systemSleeping != sleeping) {
                m_systemSleeping = sleeping;
                Q_EMIT systemSleepingChanged(m_systemSleeping);
            }
            if (!sleeping) {
                refreshPowerProfileNow();
                Q_EMIT systemResumed();
            }
        }

    Q_SIGNALS:
        void kwinCursorMoved(qreal globalX, qreal globalY);
        void powerSaverActiveChanged(bool active);
        void screenLockedChanged(bool locked);
        void systemSleepingChanged(bool sleeping);
        void systemResumed();
        void manualReloadRequested();

    private:
        KWinCursorReceiver() {
            m_kwinToggleDebounce.setSingleShot(true);
            connect(&m_kwinToggleDebounce, &QTimer::timeout, this, &KWinCursorReceiver::syncKWinScriptStateAsync);
        }

        void initWatchersOnce() {
            if (m_watchersInitialized) return;
            m_watchersInitialized = true;

            auto sbus = QDBusConnection::sessionBus();
            sbus.registerService(QStringLiteral("org.nixos.WallpaperInput"));
            sbus.registerObject(QStringLiteral("/CursorBridge"), this, QDBusConnection::ExportScriptableSlots);

            m_kwinWatcher = new QDBusServiceWatcher(
                QStringLiteral("org.kde.KWin"),
                sbus,
                QDBusServiceWatcher::WatchForRegistration,
                this
            );
            connect(m_kwinWatcher, &QDBusServiceWatcher::serviceRegistered, this, [this]() {
                m_scriptLoaded = false;
                if (m_activeConsumers > 0) {
                    m_kwinToggleDebounce.start(500);
                }
            });

            sbus.connect(
                QStringLiteral("org.freedesktop.ScreenSaver"),
                QStringLiteral("/ScreenSaver"),
                QStringLiteral("org.freedesktop.ScreenSaver"),
                QStringLiteral("ActiveChanged"),
                this,
                SLOT(onScreenSaverActiveChanged(bool))
            );

            auto sysBus = QDBusConnection::systemBus();
            sysBus.connect(
                QStringLiteral("org.freedesktop.UPower.PowerProfiles"),
                QStringLiteral("/org/freedesktop/UPower/PowerProfiles"),
                QStringLiteral("org.freedesktop.DBus.Properties"),
                QStringLiteral("PropertiesChanged"),
                this,
                SLOT(onPowerPropertiesChanged(QString,QVariantMap,QStringList))
            );
            sysBus.connect(
                QStringLiteral("net.hadess.PowerProfiles"),
                QStringLiteral("/net/hadess/PowerProfiles"),
                QStringLiteral("org.freedesktop.DBus.Properties"),
                QStringLiteral("PropertiesChanged"),
                this,
                SLOT(onPowerPropertiesChanged(QString,QVariantMap,QStringList))
            );
            sysBus.connect(
                QStringLiteral("org.freedesktop.login1"),
                QStringLiteral("/org/freedesktop/login1"),
                QStringLiteral("org.freedesktop.login1.Manager"),
                QStringLiteral("PrepareForSleep"),
                this,
                SLOT(onPrepareForSleep(bool))
            );

            refreshPowerProfileNow();
        }

        void refreshPowerProfileNow() {
            queryActiveProfileAsync(
                QStringLiteral("org.freedesktop.UPower.PowerProfiles"),
                QStringLiteral("/org/freedesktop/UPower/PowerProfiles"),
                QStringLiteral("org.freedesktop.UPower.PowerProfiles")
            );
            queryActiveProfileAsync(
                QStringLiteral("net.hadess.PowerProfiles"),
                QStringLiteral("/net/hadess/PowerProfiles"),
                QStringLiteral("net.hadess.PowerProfiles")
            );
        }

        void syncKWinScriptStateAsync() {
            if (m_scriptPath.isEmpty()) return;
            const bool shouldBeLoaded = (m_activeConsumers > 0);
            if (m_scriptLoaded == shouldBeLoaded) return;
            m_scriptLoaded = shouldBeLoaded;

            auto sbus = QDBusConnection::sessionBus();

            QDBusMessage unloadMsg = QDBusMessage::createMethodCall(
                QStringLiteral("org.kde.KWin"),
                QStringLiteral("/Scripting"),
                QStringLiteral("org.kde.kwin.Scripting"),
                QStringLiteral("unloadScript")
            );
            unloadMsg << QStringLiteral("nixos_webgl_cursor_bridge");
            sbus.asyncCall(unloadMsg);

            if (!shouldBeLoaded) return;

            QDBusMessage loadMsg = QDBusMessage::createMethodCall(
                QStringLiteral("org.kde.KWin"),
                QStringLiteral("/Scripting"),
                QStringLiteral("org.kde.kwin.Scripting"),
                QStringLiteral("loadScript")
            );
            loadMsg << m_scriptPath << QStringLiteral("nixos_webgl_cursor_bridge");

            QDBusPendingCall pending = sbus.asyncCall(loadMsg);
            auto *watcher = new QDBusPendingCallWatcher(pending, this);
            connect(watcher, &QDBusPendingCallWatcher::finished, this, [sbus](QDBusPendingCallWatcher *w) {
                w->deleteLater();
                QDBusPendingReply<int> reply = *w;

                QDBusMessage startMsg = QDBusMessage::createMethodCall(
                    QStringLiteral("org.kde.KWin"),
                    QStringLiteral("/Scripting"),
                    QStringLiteral("org.kde.kwin.Scripting"),
                    QStringLiteral("start")
                );
                sbus.asyncCall(startMsg);

                if (reply.isValid()) {
                    const int id = reply.value();
                    QDBusMessage runMsg = QDBusMessage::createMethodCall(
                        QStringLiteral("org.kde.KWin"),
                        QStringLiteral("/Scripting/Script%1").arg(id),
                        QStringLiteral("org.kde.kwin.Script"),
                        QStringLiteral("run")
                    );
                    sbus.asyncCall(runMsg);
                }
            });
        }

        void queryActiveProfileAsync(const QString &service, const QString &path, const QString &iface) {
            QDBusMessage msg = QDBusMessage::createMethodCall(
                service,
                path,
                QStringLiteral("org.freedesktop.DBus.Properties"),
                QStringLiteral("Get")
            );
            msg << iface << QStringLiteral("ActiveProfile");
            QDBusPendingCall pending = QDBusConnection::systemBus().asyncCall(msg);
            auto *watcher = new QDBusPendingCallWatcher(pending, this);
            connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
                w->deleteLater();
                QDBusPendingReply<QDBusVariant> reply = *w;
                if (reply.isValid()) {
                    updateProfileString(reply.value().variant().toString());
                }
            });
        }

        void updateProfileString(const QString &profile) {
            if (profile.isEmpty()) return;
            const bool isSaver = (profile == QStringLiteral("power-saver"));
            if (m_powerSaverActive != isSaver) {
                m_powerSaverActive = isSaver;
                Q_EMIT powerSaverActiveChanged(m_powerSaverActive);
            }
        }

        QTimer m_kwinToggleDebounce;
        QDBusServiceWatcher *m_kwinWatcher = nullptr;
        int m_activeConsumers = 0;
        bool m_watchersInitialized = false;
        bool m_scriptLoaded = false;
        bool m_powerSaverActive = false;
        bool m_screenLocked = false;
        bool m_systemSleeping = false;
        QString m_scriptPath;
    };

    class WallpaperSettingsHelper : public QObject {
        Q_OBJECT
    public:
        explicit WallpaperSettingsHelper(QObject *parent = nullptr) : QObject(parent) {}

        Q_INVOKABLE QString cacheSummary() const {
            const QString cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
                                     + QStringLiteral("/nixos-webgl-wallpaper");
            QDir dir(cacheDir);
            if (!dir.exists()) {
                return QStringLiteral("Empty (0 snapshots)");
            }
            const QFileInfoList snaps = dir.entryInfoList(QStringList() << QStringLiteral("snap_*.jpg"), QDir::Files);
            qint64 totalBytes = 0;
            for (const QFileInfo &fi : snaps) {
                totalBytes += fi.size();
            }
            const double mb = static_cast<double>(totalBytes) / (1024.0 * 1024.0);
            return QStringLiteral("%1 snapshot%2 (%3 MB)")
                .arg(snaps.size())
                .arg(snaps.size() == 1 ? QString() : QStringLiteral("s"))
                .arg(mb, 0, 'f', 2);
        }

        Q_INVOKABLE void clearDiskCache() {
            const QString cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
                                     + QStringLiteral("/nixos-webgl-wallpaper");
            QDir dir(cacheDir);
            if (dir.exists()) {
                const QFileInfoList files = dir.entryInfoList(
                    QStringList() << QStringLiteral("snap_*.jpg") << QStringLiteral("*.tmp.jpg"),
                    QDir::Files
                );
                for (const QFileInfo &fi : files) {
                    QFile::remove(fi.absoluteFilePath());
                }
            }
            SnapshotStore::instance()->clearMemory();
        }

        Q_INVOKABLE void triggerManualReload() {
            KWinCursorReceiver::instance()->requestManualReload();
        }
    };

    class WallpaperInputBridge : public QObject {
        Q_OBJECT
        Q_PROPERTY(QWindow* targetWindow READ targetWindow WRITE setTargetWindow NOTIFY targetWindowChanged)
        Q_PROPERTY(QQuickItem* webView READ webView WRITE setWebView NOTIFY webViewChanged)
        Q_PROPERTY(QRect windowScreenGeometry READ windowScreenGeometry NOTIFY windowScreenGeometryChanged)
        Q_PROPERTY(bool active READ active WRITE setActive NOTIFY activeChanged)
        Q_PROPERTY(bool kwinMonitorActive READ kwinMonitorActive WRITE setKwinMonitorActive NOTIFY kwinMonitorActiveChanged)
        Q_PROPERTY(bool trackOverWindows READ trackOverWindows WRITE setTrackOverWindows NOTIFY trackOverWindowsChanged)
        Q_PROPERTY(bool independentScreenMouse READ independentScreenMouse WRITE setIndependentScreenMouse NOTIFY independentScreenMouseChanged)
        Q_PROPERTY(bool resetMouseOnLeave READ resetMouseOnLeave WRITE setResetMouseOnLeave NOTIFY resetMouseOnLeaveChanged)
        Q_PROPERTY(bool cursorInsideScreen READ cursorInsideScreen NOTIFY cursorInsideScreenChanged)
        Q_PROPERTY(bool powerSaverActive READ powerSaverActive NOTIFY powerSaverActiveChanged)
        Q_PROPERTY(bool screenLocked READ screenLocked NOTIFY screenLockedChanged)
        Q_PROPERTY(bool systemSleeping READ systemSleeping NOTIFY systemSleepingChanged)
        Q_PROPERTY(QString watchedFileUrl READ watchedFileUrl WRITE setWatchedFileUrl NOTIFY watchedFileUrlChanged)
        Q_PROPERTY(bool watchFileChanges READ watchFileChanges WRITE setWatchFileChanges NOTIFY watchFileChangesChanged)
        Q_PROPERTY(bool hasSnapshot READ hasSnapshot NOTIFY snapshotUrlChanged)
        Q_PROPERTY(QString snapshotUrl READ snapshotUrl NOTIFY snapshotUrlChanged)
        Q_PROPERTY(QString kwinScriptPath READ kwinScriptPath WRITE setKwinScriptPath NOTIFY kwinScriptPathChanged)

    public:
        explicit WallpaperInputBridge(QObject *parent = nullptr) : QObject(parent) {
            m_coalesceTimer.setInterval(16);
            connect(&m_coalesceTimer, &QTimer::timeout, this, &WallpaperInputBridge::flushPendingCursor);

            m_reloadDebounceTimer.setSingleShot(true);
            m_reloadDebounceTimer.setInterval(250);
            connect(&m_reloadDebounceTimer, &QTimer::timeout, this, [this]() {
                rewatchLocalFile();
                if (m_watchFileChanges) {
                    Q_EMIT watchedFileModified();
                }
            });

            connect(&m_fileWatcher, &QFileSystemWatcher::fileChanged, this, [this](const QString &) {
                m_reloadDebounceTimer.start();
            });

            auto *hub = KWinCursorReceiver::instance();

            connect(hub, &KWinCursorReceiver::powerSaverActiveChanged, this, [this](bool) {
                Q_EMIT powerSaverActiveChanged();
            });
            connect(hub, &KWinCursorReceiver::screenLockedChanged, this, [this](bool) {
                Q_EMIT screenLockedChanged();
            });
            connect(hub, &KWinCursorReceiver::systemSleepingChanged, this, [this](bool) {
                Q_EMIT systemSleepingChanged();
            });
            connect(hub, &KWinCursorReceiver::systemResumed, this, [this]() {
                Q_EMIT systemResumed();
            });
            connect(hub, &KWinCursorReceiver::manualReloadRequested, this, [this]() {
                Q_EMIT manualReloadRequested();
            });

            connect(hub, &KWinCursorReceiver::kwinCursorMoved, this, [this](qreal gx, qreal gy) {
                const QRectF sRect = effectiveScreenRect();
                const bool isInside = sRect.contains(gx, gy);

                setCursorInsideScreen(isInside);

                if (!m_active) return;

                if (isInside) {
                    if (m_desktopHasDirectHover) return;
                    if (m_trackOverWindows) {
                        queueCursor(gx - sRect.x(), gy - sRect.y(), false);
                    }
                } else {
                    m_desktopHasDirectHover = false;
                    if (m_wasInsideForReset) {
                        m_wasInsideForReset = false;
                        if (m_resetMouseOnLeave) {
                            m_hasPendingMove = false;
                            m_coalesceTimer.stop();
                            m_lastX = -99999.0;
                            m_lastY = -99999.0;
                            const QRectF r = effectiveScreenRect();
                            deliverNativeHover(r.width() * 0.5, r.height() * 0.5);
                            Q_EMIT cursorResetToCenter();
                            return;
                        }
                    }
                    if (!m_independentScreenMouse && m_trackOverWindows) {
                        queueCursor(gx - sRect.x(), gy - sRect.y(), false);
                    }
                }
            });
        }

        ~WallpaperInputBridge() override {
            updateKWinSubscription(false);
            if (m_targetWindow) {
                m_targetWindow->removeEventFilter(this);
            }
        }

        QWindow *targetWindow() const { return m_targetWindow; }
        void setTargetWindow(QWindow *w) {
            if (m_targetWindow == w) return;
            if (m_targetWindow) {
                m_targetWindow->removeEventFilter(this);
                disconnect(m_targetWindow, nullptr, this, nullptr);
            }
            m_targetWindow = w;
            if (m_targetWindow) {
                m_targetWindow->installEventFilter(this);
                connect(m_targetWindow, &QWindow::screenChanged, this, &WallpaperInputBridge::bindScreen);
                bindScreen(m_targetWindow->screen());
            } else {
                bindScreen(nullptr);
            }
            Q_EMIT targetWindowChanged();
        }

        QQuickItem *webView() const { return m_webView; }
        void setWebView(QQuickItem *item) {
            if (m_webView == item) return;
            m_webView = item;
            m_nativeHoverVerified = false;
            m_sentHoverEnter = false;
            Q_EMIT webViewChanged();
        }

        QRect windowScreenGeometry() const { return m_windowScreenGeometry; }

        bool active() const { return m_active; }
        void setActive(bool a) {
            if (m_active == a) return;
            m_active = a;
            if (!m_active) {
                m_coalesceTimer.stop();
                m_hasPendingMove = false;
            }
            syncKWinNeed();
            Q_EMIT activeChanged();
        }

        bool kwinMonitorActive() const { return m_kwinMonitorActive; }
        void setKwinMonitorActive(bool ka) {
            if (m_kwinMonitorActive == ka) return;
            m_kwinMonitorActive = ka;
            syncKWinNeed();
            Q_EMIT kwinMonitorActiveChanged();
        }

        bool trackOverWindows() const { return m_trackOverWindows; }
        void setTrackOverWindows(bool t) {
            if (m_trackOverWindows == t) return;
            m_trackOverWindows = t;
            syncKWinNeed();
            Q_EMIT trackOverWindowsChanged();
        }

        bool independentScreenMouse() const { return m_independentScreenMouse; }
        void setIndependentScreenMouse(bool ind) {
            if (m_independentScreenMouse == ind) return;
            m_independentScreenMouse = ind;
            Q_EMIT independentScreenMouseChanged();
        }

        bool resetMouseOnLeave() const { return m_resetMouseOnLeave; }
        void setResetMouseOnLeave(bool r) {
            if (m_resetMouseOnLeave == r) return;
            m_resetMouseOnLeave = r;
            syncKWinNeed();
            Q_EMIT resetMouseOnLeaveChanged();
        }

        bool cursorInsideScreen() const { return m_cursorInsideScreen; }

        bool powerSaverActive() const {
            return KWinCursorReceiver::instance()->powerSaverActive();
        }

        bool screenLocked() const {
            return KWinCursorReceiver::instance()->screenLocked();
        }

        bool systemSleeping() const {
            return KWinCursorReceiver::instance()->systemSleeping();
        }

        QString watchedFileUrl() const { return m_watchedFileUrl; }
        void setWatchedFileUrl(const QString &urlStr) {
            if (m_watchedFileUrl == urlStr) return;
            m_watchedFileUrl = urlStr;
            m_nativeHoverVerified = false;
            m_sentHoverEnter = false;
            rewatchLocalFile();
            updateSnapshotCachePath();
            Q_EMIT watchedFileUrlChanged();
        }

        bool watchFileChanges() const { return m_watchFileChanges; }
        void setWatchFileChanges(bool w) {
            if (m_watchFileChanges == w) return;
            m_watchFileChanges = w;
            rewatchLocalFile();
            Q_EMIT watchFileChangesChanged();
        }

        bool hasSnapshot() const {
            if (m_snapshotKey.isEmpty()) return false;
            return SnapshotStore::instance()->hasImageOrDisk(m_snapshotKey, m_snapshotFilePath);
        }

        QString snapshotUrl() const {
            if (!hasSnapshot()) return QString();
            return QStringLiteral("image://nixoswallpapersnap/%1/%2").arg(m_snapshotKey).arg(m_snapshotVersion);
        }

        QString kwinScriptPath() const { return m_kwinScriptPath; }
        void setKwinScriptPath(const QString &p) {
            if (m_kwinScriptPath == p) return;
            m_kwinScriptPath = p;
            KWinCursorReceiver::instance()->setScriptPath(p);
            syncKWinNeed();
            Q_EMIT kwinScriptPathChanged();
        }

        Q_INVOKABLE QString readTextFile(const QString &filePath) const {
            QFile f(filePath);
            if (!f.open(QIODevice::ReadOnly | QIODevice::Text)) {
                return QString();
            }
            return QString::fromUtf8(f.readAll());
        }

        Q_INVOKABLE void confirmNativeHoverWorking() {
            m_nativeHoverVerified = true;
        }

        Q_INVOKABLE void resetNativeHoverState() {
            m_nativeHoverVerified = false;
            m_sentHoverEnter = false;
        }

        Q_INVOKABLE bool storeSnapshot(const QVariant &imageVariant) {
            if (m_snapshotKey.isEmpty() || m_snapshotFilePath.isEmpty()) return false;
            QImage img = imageVariant.value<QImage>();
            if (img.isNull() || img.width() < 64 || img.height() < 64) return false;

            bool hasVisibleContent = false;
            const int w = img.width();
            const int h = img.height();
            for (int gy = 1; gy <= 16 && !hasVisibleContent; ++gy) {
                const int py = (h * gy) / 17;
                for (int gx = 1; gx <= 16; ++gx) {
                    const int px = (w * gx) / 17;
                    const QRgb rgb = img.pixel(px, py);
                    if (qRed(rgb) > 6 || qGreen(rgb) > 6 || qBlue(rgb) > 6) {
                        hasVisibleContent = true;
                        break;
                    }
                }
            }
            if (!hasVisibleContent) return false;

            SnapshotStore::instance()->putMemoryImage(m_snapshotKey, img);
            m_snapshotVersion++;
            Q_EMIT snapshotUrlChanged();

            if (m_savingSnapshot) {
                m_queuedSnapshot = img;
                m_hasQueuedSnapshot = true;
            } else {
                startDiskSaveWorker(img);
            }
            return true;
        }

    Q_SIGNALS:
        void targetWindowChanged();
        void webViewChanged();
        void windowScreenGeometryChanged();
        void activeChanged();
        void kwinMonitorActiveChanged();
        void trackOverWindowsChanged();
        void independentScreenMouseChanged();
        void resetMouseOnLeaveChanged();
        void cursorInsideScreenChanged();
        void powerSaverActiveChanged();
        void screenLockedChanged();
        void systemSleepingChanged();
        void systemResumed();
        void manualReloadRequested();
        void watchedFileUrlChanged();
        void watchFileChangesChanged();
        void watchedFileModified();
        void snapshotUrlChanged();
        void kwinScriptPathChanged();

        void cursorMoved(qreal x, qreal y);
        void probeNativeHover();
        void cursorResetToCenter();
        void mousePressed(qreal x, qreal y);
        void mouseReleased(qreal x, qreal y);
        void wheelScrolled(qreal x, qreal y, qreal deltaX, qreal deltaY);

    protected:
        bool eventFilter(QObject *watched, QEvent *event) override {
            if (watched != m_targetWindow) return false;

            switch (event->type()) {
                case QEvent::HoverEnter: {
                    m_desktopHasDirectHover = true;
                    setCursorInsideScreen(true);
                    break;
                }
                case QEvent::MouseMove: {
                    auto *me = static_cast<QMouseEvent *>(event);
                    const QPointF p = me->position();
                    m_desktopHasDirectHover = true;
                    setCursorInsideScreen(true);
                    if (m_active) queueCursor(p.x(), p.y(), true);
                    break;
                }
                case QEvent::HoverMove: {
                    auto *he = static_cast<QHoverEvent *>(event);
                    const QPointF p = he->position();
                    m_desktopHasDirectHover = true;
                    setCursorInsideScreen(true);
                    if (m_active) queueCursor(p.x(), p.y(), true);
                    break;
                }
                case QEvent::DragEnter:
                case QEvent::DragMove: {
                    auto *de = static_cast<QDragMoveEvent *>(event);
                    const QPointF p = de->position();
                    m_desktopHasDirectHover = true;
                    setCursorInsideScreen(true);
                    if (m_active) queueCursor(p.x(), p.y(), true);
                    break;
                }
                case QEvent::Leave:
                case QEvent::HoverLeave: {
                    m_desktopHasDirectHover = false;
                    if (!m_trackOverWindows) {
                        setCursorInsideScreen(false);
                        if (m_resetMouseOnLeave && m_active) {
                            m_hasPendingMove = false;
                            m_coalesceTimer.stop();
                            const QRectF r = effectiveScreenRect();
                            deliverNativeHover(r.width() * 0.5, r.height() * 0.5);
                            Q_EMIT cursorResetToCenter();
                        }
                    }
                    break;
                }
                case QEvent::MouseButtonPress: {
                    auto *me = static_cast<QMouseEvent *>(event);
                    const QPointF p = me->position();
                    m_desktopHasDirectHover = true;
                    setCursorInsideScreen(true);
                    if (m_active && me->button() == Qt::LeftButton) {
                        m_isLeftButtonDown = true;
                        Q_EMIT mousePressed(qRound(p.x()), qRound(p.y()));
                    }
                    break;
                }
                case QEvent::MouseButtonRelease: {
                    auto *me = static_cast<QMouseEvent *>(event);
                    const QPointF p = me->position();
                    if (me->button() == Qt::LeftButton) {
                        m_isLeftButtonDown = false;
                        if (m_active) {
                            Q_EMIT mouseReleased(qRound(p.x()), qRound(p.y()));
                        }
                    }
                    break;
                }
                case QEvent::Wheel: {
                    auto *we = static_cast<QWheelEvent *>(event);
                    const QPointF p = we->position();
                    const QPoint delta = we->angleDelta();
                    if (m_active && !delta.isNull()) {
                        Q_EMIT wheelScrolled(qRound(p.x()), qRound(p.y()), delta.x(), delta.y());
                    }
                    break;
                }
                default:
                    break;
            }

            return false;
        }

    private:
        void startDiskSaveWorker(const QImage &img) {
            m_savingSnapshot = true;
            const QString targetPath = m_snapshotFilePath;
            QPointer<WallpaperInputBridge> self(this);

            QThreadPool::globalInstance()->start([self, img, targetPath]() {
                QFileInfo fi(targetPath);
                QDir dir = fi.dir();
                dir.mkpath(dir.absolutePath());

                const QString tmpPath = targetPath + QStringLiteral(".tmp.jpg");
                if (img.save(tmpPath, "JPG", 92)) {
                    QFile::remove(targetPath);
                    QFile::rename(tmpPath, targetPath);
                }

                pruneStaleCacheFiles(dir);

                if (auto *app = QCoreApplication::instance()) {
                    QMetaObject::invokeMethod(app, [self]() {
                        if (!self) return;
                        self->m_savingSnapshot = false;
                        if (self->m_hasQueuedSnapshot) {
                            QImage next = self->m_queuedSnapshot;
                            self->m_queuedSnapshot = QImage();
                            self->m_hasQueuedSnapshot = false;
                            self->startDiskSaveWorker(next);
                        }
                    }, Qt::QueuedConnection);
                }
            });
        }

        static void pruneStaleCacheFiles(const QDir &dir) {
            const QFileInfoList tmpFiles = dir.entryInfoList(QStringList() << QStringLiteral("*.tmp.jpg"), QDir::Files);
            for (const QFileInfo &t : tmpFiles) {
                QFile::remove(t.absoluteFilePath());
            }

            const QFileInfoList snaps = dir.entryInfoList(
                QStringList() << QStringLiteral("snap_*.jpg"),
                QDir::Files,
                QDir::Time
            );
            const QDateTime cutoff = QDateTime::currentDateTimeUtc().addDays(-7);
            for (int i = 0; i < snaps.size(); ++i) {
                if (i >= 8 || snaps.at(i).lastModified().toUTC() < cutoff) {
                    QFile::remove(snaps.at(i).absoluteFilePath());
                }
            }
        }

        QQuickItem *findRenderDelegate() const {
            if (!m_webView) return nullptr;
            const auto children = m_webView->childItems();
            for (QQuickItem *child : children) {
                if (child && child->isVisible() && child->width() > 0 && child->height() > 0) {
                    return child;
                }
            }
            return nullptr;
        }

        bool deliverNativeHover(qreal lx, qreal ly) {
            QQuickItem *delegate = findRenderDelegate();
            if (!delegate) return false;

            const QPointF pos(lx, ly);
            const QPointF globalPos = effectiveScreenRect().topLeft() + pos;

            if (!m_sentHoverEnter) {
                m_sentHoverEnter = true;
                QHoverEvent enterEv(QEvent::HoverEnter, pos, globalPos, QPointF(-1, -1));
                QCoreApplication::sendEvent(delegate, &enterEv);
            }

            QHoverEvent moveEv(QEvent::HoverMove, pos, globalPos, m_lastNativePos);
            m_lastNativePos = pos;
            return QCoreApplication::sendEvent(delegate, &moveEv);
        }

        void updateSnapshotCachePath() {
            const QString cacheDir = QStandardPaths::writableLocation(QStandardPaths::GenericCacheLocation)
                                     + QStringLiteral("/nixos-webgl-wallpaper");
            const QString screenTag = m_boundScreen
                ? m_boundScreen->name()
                : QStringLiteral("%1x%2").arg(m_windowScreenGeometry.width()).arg(m_windowScreenGeometry.height());
            const QByteArray keyBytes = (m_watchedFileUrl + QStringLiteral("|") + screenTag).toUtf8();
            const QString nextKey = QString::fromLatin1(
                QCryptographicHash::hash(keyBytes, QCryptographicHash::Sha256).toHex().left(16)
            );
            const QString nextPath = cacheDir + QStringLiteral("/snap_") + nextKey + QStringLiteral(".jpg");

            if (m_snapshotKey != nextKey || m_snapshotFilePath != nextPath) {
                m_snapshotKey = nextKey;
                m_snapshotFilePath = nextPath;
                SnapshotStore::instance()->registerDiskPath(m_snapshotKey, m_snapshotFilePath);
                m_snapshotVersion++;
                Q_EMIT snapshotUrlChanged();
            }
        }

        void setCursorInsideScreen(bool inside) {
            if (inside) m_wasInsideForReset = true;
            if (m_cursorInsideScreen != inside) {
                m_cursorInsideScreen = inside;
                Q_EMIT cursorInsideScreenChanged();
            }
        }

        void syncKWinNeed() {
            const bool needKWin = !m_kwinScriptPath.isEmpty() && m_kwinMonitorActive;
            updateKWinSubscription(needKWin);
        }

        void updateKWinSubscription(bool subscribe) {
            if (m_subscribedToKWin == subscribe) return;
            m_subscribedToKWin = subscribe;
            KWinCursorReceiver::instance()->updateKWinConsumerCount(subscribe ? 1 : -1);
        }

        void rewatchLocalFile() {
            const QStringList current = m_fileWatcher.files();
            if (!current.isEmpty()) {
                m_fileWatcher.removePaths(current);
            }
            if (!m_watchFileChanges || m_watchedFileUrl.isEmpty()) return;

            QUrl url(m_watchedFileUrl);
            const QString localPath = url.isLocalFile() ? url.toLocalFile() : m_watchedFileUrl;
            if (QFileInfo::exists(localPath)) {
                m_fileWatcher.addPath(localPath);
            }
        }

        void bindScreen(QScreen *scr) {
            if (m_boundScreen) {
                disconnect(m_boundScreen, nullptr, this, nullptr);
            }
            m_boundScreen = scr;
            if (m_boundScreen) {
                connect(m_boundScreen, &QScreen::geometryChanged, this, &WallpaperInputBridge::updateScreenGeometry);
            }
            updateScreenGeometry();
        }

        void updateScreenGeometry() {
            const QRect nextRect = m_boundScreen ? m_boundScreen->geometry() : QRect();
            if (m_windowScreenGeometry != nextRect) {
                m_windowScreenGeometry = nextRect;
                updateSnapshotCachePath();
                Q_EMIT windowScreenGeometryChanged();
            }
        }

        void queueCursor(qreal lx, qreal ly, bool fromDirectDesktop) {
            const qreal rx = qRound(lx);
            const qreal ry = qRound(ly);
            if (qAbs(rx - m_lastX) < 1.0 && qAbs(ry - m_lastY) < 1.0) return;
            m_pendingX = rx;
            m_pendingY = ry;
            m_pendingFromDesktop = fromDirectDesktop;
            m_hasPendingMove = true;
            if (!m_coalesceTimer.isActive()) {
                flushPendingCursor();
                m_coalesceTimer.start();
            }
        }

        void flushPendingCursor() {
            if (!m_hasPendingMove) {
                m_coalesceTimer.stop();
                return;
            }
            m_hasPendingMove = false;
            m_lastX = m_pendingX;
            m_lastY = m_pendingY;

            const bool sentNative = deliverNativeHover(m_lastX, m_lastY);

            if (sentNative && m_nativeHoverVerified && m_pendingFromDesktop && !m_isLeftButtonDown) {
                return;
            }

            Q_EMIT cursorMoved(m_lastX, m_lastY);

            if (sentNative && !m_nativeHoverVerified && m_pendingFromDesktop && (++m_probeCounter % 8 == 1)) {
                Q_EMIT probeNativeHover();
            }
        }

        QRectF effectiveScreenRect() const {
            if (m_windowScreenGeometry.width() > 0 && m_windowScreenGeometry.height() > 0) {
                return QRectF(m_windowScreenGeometry);
            }
            if (m_targetWindow && m_targetWindow->screen()) {
                return QRectF(m_targetWindow->screen()->geometry());
            }
            return QRectF(0, 0, 1920, 1080);
        }

        QWindow *m_targetWindow = nullptr;
        QQuickItem *m_webView = nullptr;
        QScreen *m_boundScreen = nullptr;
        QRect m_windowScreenGeometry;
        QTimer m_coalesceTimer;
        QTimer m_reloadDebounceTimer;
        QFileSystemWatcher m_fileWatcher;
        QPointF m_lastNativePos{0.0, 0.0};
        QImage m_queuedSnapshot;
        quint64 m_snapshotVersion = 1;
        int m_probeCounter = 0;
        bool m_active = true;
        bool m_kwinMonitorActive = true;
        bool m_trackOverWindows = true;
        bool m_independentScreenMouse = true;
        bool m_resetMouseOnLeave = true;
        bool m_cursorInsideScreen = true;
        bool m_wasInsideForReset = true;
        bool m_desktopHasDirectHover = false;
        bool m_isLeftButtonDown = false;
        bool m_nativeHoverVerified = false;
        bool m_sentHoverEnter = false;
        bool m_watchFileChanges = true;
        bool m_subscribedToKWin = false;
        bool m_hasPendingMove = false;
        bool m_pendingFromDesktop = false;
        bool m_savingSnapshot = false;
        bool m_hasQueuedSnapshot = false;
        QString m_watchedFileUrl;
        QString m_snapshotKey;
        QString m_snapshotFilePath;
        QString m_kwinScriptPath;
        qreal m_pendingX = 0.0;
        qreal m_pendingY = 0.0;
        qreal m_lastX = -99999.0;
        qreal m_lastY = -99999.0;
    };

    class WallpaperInputPlugin : public QQmlExtensionPlugin {
        Q_OBJECT
        Q_PLUGIN_METADATA(IID QQmlExtensionInterface_iid)
    public:
        void registerTypes(const char *uri) override {
            qmlRegisterType<WallpaperInputBridge>(uri, 1, 0, "WallpaperInputBridge");
            qmlRegisterType<WallpaperSettingsHelper>(uri, 1, 0, "WallpaperSettingsHelper");
            qmlRegisterType<WallpaperInputBridge>("WallpaperInput", 1, 0, "WallpaperInputBridge");
            qmlRegisterType<WallpaperSettingsHelper>("WallpaperInput", 1, 0, "WallpaperSettingsHelper");
        }

        void initializeEngine(QQmlEngine *engine, const char *uri) override {
            Q_UNUSED(uri);
            if (engine && !engine->imageProvider(QStringLiteral("nixoswallpapersnap"))) {
                engine->addImageProvider(QStringLiteral("nixoswallpapersnap"), new WallpaperSnapshotProvider());
            }
        }
    };

    #include "wallpaperinput.moc"
  '';

  kwinCursorScript = pkgs.writeText "kwin-cursor-bridge.js" ''
    var lastX = -99999;
    var lastY = -99999;
    var lastTime = 0;

    function forwardCursor() {
        var now = Date.now();
        if (now - lastTime < 16) return;
        var p = workspace.cursorPos;
        if (!p) return;
        var ix = Math.round(p.x);
        var iy = Math.round(p.y);
        if (ix === lastX && iy === lastY) return;
        lastX = ix;
        lastY = iy;
        lastTime = now;
        callDBus(
            "org.nixos.WallpaperInput",
            "/CursorBridge",
            "org.nixos.WallpaperInput",
            "notifyCursor",
            ix,
            iy
        );
    }

    if (workspace && workspace.cursorPosChanged) {
        workspace.cursorPosChanged.connect(forwardCursor);
        forwardCursor();
    }
  '';

  browserBridgeJs = pkgs.writeText "wallpaper-bridge.js" ''
    (function() {
        if (window.__nixosWallpaperBridgeInstalled) return;
        window.__nixosWallpaperBridgeInstalled = true;

        window.__webglContextLost = false;
        window.addEventListener("webglcontextlost", function() {
            window.__webglContextLost = true;
        }, true);
        window.addEventListener("webglcontextrestored", function() {
            window.__webglContextLost = false;
        }, true);

        window.__rawPerfNow = performance.now.bind(performance);
        window.__lastTrustedMove = 0;
        window.addEventListener("mousemove", function(e) {
            if (e.isTrusted) {
                window.__lastTrustedMove = window.__rawPerfNow();
            }
        }, { capture: true, passive: true });

        window.__totalPausedDurationMs = 0;
        window.__pauseStartRawMs = null;
        window.__virtualTimeContinuity = true;

        performance.now = function() {
            var raw = window.__rawPerfNow();
            if (!window.__virtualTimeContinuity) {
                return raw;
            }
            var activePause = (window.__pauseStartRawMs !== null)
                ? (raw - window.__pauseStartRawMs)
                : 0;
            return raw - window.__totalPausedDurationMs - activePause;
        };

        window.__setVirtualTimeContinuity = function(enabled) {
            var nextState = Boolean(enabled);
            if (window.__virtualTimeContinuity === nextState) return;
            if (!nextState) {
                window.__pauseStartRawMs = null;
            } else if (window.__universalPaused) {
                window.__pauseStartRawMs = window.__rawPerfNow();
            }
            window.__virtualTimeContinuity = nextState;
        };

        window.__rawRAF = window.requestAnimationFrame.bind(window);
        window.__rawCAF = window.cancelAnimationFrame.bind(window);
        window.__pausedCallbacks = new Map();
        window.__nextPausedRafId = -1;
        window.__universalPaused = false;
        window.__resumeFramesPainted = false;
        window.__lastViewportW = window.innerWidth;
        window.__lastViewportH = window.innerHeight;

        window.requestAnimationFrame = function(cb) {
            var wrappedCb = function(rawTimestamp) {
                var effectiveTime = window.__virtualTimeContinuity
                    ? performance.now()
                    : rawTimestamp;
                cb(effectiveTime);
            };
            if (window.__universalPaused) {
                var fakeId = window.__nextPausedRafId--;
                window.__pausedCallbacks.set(fakeId, wrappedCb);
                return fakeId;
            }
            return window.__rawRAF(wrappedCb);
        };

        window.cancelAnimationFrame = function(id) {
            if (typeof id === "number" && id < 0) {
                window.__pausedCallbacks.delete(id);
                return;
            }
            window.__rawCAF(id);
        };

        window.__wallpaperSetPaused = function(paused) {
            var nextPaused = Boolean(paused);
            if (window.__universalPaused === nextPaused) return;
            window.__universalPaused = nextPaused;

            if (nextPaused) {
                window.__resumeFramesPainted = false;
                if (window.__pauseStartRawMs === null) {
                    window.__pauseStartRawMs = window.__rawPerfNow();
                }
                if (typeof window.__setWallpaperPaused === "function") {
                    try { window.__setWallpaperPaused(true); } catch (e) {}
                }
            } else {
                if (window.__pauseStartRawMs !== null) {
                    if (window.__virtualTimeContinuity) {
                        window.__totalPausedDurationMs += (window.__rawPerfNow() - window.__pauseStartRawMs);
                    }
                    window.__pauseStartRawMs = null;
                }
                if (typeof window.__setWallpaperPaused === "function") {
                    try { window.__setWallpaperPaused(false); } catch (e) {}
                }
                if (window.__pausedCallbacks.size > 0) {
                    var queued = Array.from(window.__pausedCallbacks.values());
                    window.__pausedCallbacks.clear();
                    for (var i = 0; i < queued.length; i++) {
                        window.__rawRAF(queued[i]);
                    }
                }
            }
        };

        window.__wallpaperResumeAndVerify = function(forceResize) {
            if (window.__webglContextLost) {
                return "reload";
            }
            var canvases = document.querySelectorAll("canvas");
            for (var i = 0; i < canvases.length; i++) {
                var c = canvases[i];
                if (c.width === 0 || c.height === 0) return "reload";
                try {
                    var gl = c.getContext("webgl2") || c.getContext("webgl");
                    if (gl && gl.isContextLost()) return "reload";
                } catch (e) {}
            }

            window.__resumeFramesPainted = false;
            window.__wallpaperSetPaused(false);

            if (forceResize ||
                window.innerWidth !== window.__lastViewportW ||
                window.innerHeight !== window.__lastViewportH) {
                window.__lastViewportW = window.innerWidth;
                window.__lastViewportH = window.innerHeight;
                window.dispatchEvent(new Event("resize"));
            }

            window.__rawRAF(function() {
                window.__rawRAF(function() {
                    window.__resumeFramesPainted = true;
                });
            });
            return "ok";
        };

        window.__activeRangeSlider = null;
        window.__lastClickTime = 0;
        window.__lastClickX = -9999;
        window.__lastClickY = -9999;

        function updateSliderAt(slider, clientX) {
            var rect = slider.getBoundingClientRect();
            if (rect.width <= 0) return;
            var ratio = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
            var min = parseFloat(slider.min || "0");
            var max = parseFloat(slider.max || "1");
            var step = parseFloat(slider.step || "0.01");
            var val = min + ratio * (max - min);
            if (step > 0) {
                val = Math.round(val / step) * step;
            }
            slider.value = val;
            slider.dispatchEvent(new Event("input", { bubbles: true }));
            slider.dispatchEvent(new Event("change", { bubbles: true }));
        }

        window.__wM = function(x, y) {
            if (window.__universalPaused) return;
            if (window.__activeRangeSlider) {
                updateSliderAt(window.__activeRangeSlider, x);
            }
            if (window.__rawPerfNow() - window.__lastTrustedMove < 24) return;
            window.dispatchEvent(new MouseEvent("mousemove", {
                clientX: x,
                clientY: y,
                bubbles: true
            }));
        };

        window.__wallpaperInput = function(type, x, y, dx, dy) {
            if (window.__universalPaused) return;

            if (type === "move") {
                window.__wM(x, y);
            } else if (type === "center") {
                window.__activeRangeSlider = null;
                window.dispatchEvent(new MouseEvent("mousemove", {
                    clientX: window.innerWidth * 0.5,
                    clientY: window.innerHeight * 0.5,
                    bubbles: true
                }));
            } else if (type === "down") {
                var elDown = document.elementFromPoint(x, y) || document.body;
                if (elDown && elDown.tagName === "INPUT" && elDown.type === "range") {
                    window.__activeRangeSlider = elDown;
                    updateSliderAt(elDown, x);
                }
                elDown.dispatchEvent(new MouseEvent("mousedown", {
                    clientX: x,
                    clientY: y,
                    button: 0,
                    buttons: 1,
                    bubbles: true
                }));
            } else if (type === "up") {
                window.__activeRangeSlider = null;
                var elUp = document.elementFromPoint(x, y) || document.body;
                elUp.dispatchEvent(new MouseEvent("mouseup", {
                    clientX: x,
                    clientY: y,
                    button: 0,
                    buttons: 0,
                    bubbles: true
                }));
                elUp.dispatchEvent(new MouseEvent("click", {
                    clientX: x,
                    clientY: y,
                    button: 0,
                    bubbles: true
                }));
                var now = window.__rawPerfNow();
                if ((now - window.__lastClickTime) < 340 &&
                    Math.abs(x - window.__lastClickX) < 10 &&
                    Math.abs(y - window.__lastClickY) < 10) {
                    elUp.dispatchEvent(new MouseEvent("dblclick", {
                        clientX: x,
                        clientY: y,
                        button: 0,
                        bubbles: true
                    }));
                    window.__lastClickTime = 0;
                } else {
                    window.__lastClickTime = now;
                    window.__lastClickX = x;
                    window.__lastClickY = y;
                }
            } else if (type === "wheel") {
                window.dispatchEvent(new WheelEvent("wheel", {
                    clientX: x,
                    clientY: y,
                    deltaX: -dx,
                    deltaY: -dy,
                    bubbles: true,
                    cancelable: true
                }));
            }
        };
    })();
  '';

  metadataJson = pkgs.writeText "metadata.json" ''
    {
      "KPackageStructure": "Plasma/Wallpaper",
      "KPlugin": {
        "Authors": [
          {
            "Name": "Declarative WebWallpaper"
          }
        ],
        "Category": "Wallpaper",
        "Description": "Hardware-accelerated HTML5/WebGL Wallpaper with Offline Asset Cache, Lossless Continuity Shield & Smart Pause",
        "Icon": "preferences-desktop-wallpaper",
        "Id": "org.nixos.webglwallpaper",
        "License": "GPL-3.0-or-later",
        "Name": "NixOS WebGL Wallpaper",
        "ServiceTypes": [
          "Plasma/Wallpaper"
        ],
        "Version": "3.0.0"
      },
      "X-KDE-ParentApp": "org.kde.plasmashell",
      "X-Plasma-API-Minimum-Version": "6.0",
      "X-Plasma-MainScript": "ui/main.qml"
    }
  '';

  configMainXml = pkgs.writeText "main.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <kcfg xmlns="http://www.kde.org/standards/kcfg/1.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://www.kde.org/standards/kcfg/1.0
          http://www.kde.org/standards/kcfg/1.0/kcfg.xsd">
      <kcfgfile name=""/>
      <group name="General">
        <entry name="Url" type="String">
          <label>HTML/WebGL Wallpaper URL or File Path</label>
          <default>${defaultWallpaperUrl}</default>
        </entry>
        <entry name="InjectOfflineAssets" type="Bool">
          <label>Provide local /nix/store Three.js and Tux.svg URLs to local HTML wallpapers</label>
          <default>true</default>
        </entry>
        <entry name="AutoReloadOnModify" type="Bool">
          <label>Automatically hot-reload wallpaper when the local HTML file is saved</label>
          <default>true</default>
        </entry>
        <entry name="SmartPause" type="Bool">
          <label>Smart Pause on Fullscreen or Obscuring Windows</label>
          <default>true</default>
        </entry>
        <entry name="PauseOnMaximized" type="Bool">
          <label>Also pause when any window is maximized on this monitor</label>
          <default>true</default>
        </entry>
        <entry name="PauseOnTiledCoverage" type="Bool">
          <label>Also pause when tiled/floating windows cover >=90% of this monitor</label>
          <default>true</default>
        </entry>
        <entry name="PauseOnPowerSave" type="Bool">
          <label>Auto-pause on system Power Save mode or Screen Lock</label>
          <default>true</default>
        </entry>
        <entry name="InteractiveMouse" type="Bool">
          <label>Enable Mouse Position, Click, Drag, and Scrollwheel Interactivity</label>
          <default>true</default>
        </entry>
        <entry name="TrackOverWindows" type="Bool">
          <label>Continue tracking mouse while dragging or hovering over windows</label>
          <default>true</default>
        </entry>
        <entry name="IndependentScreenMouse" type="Bool">
          <label>Keep mouse tracking independent per monitor</label>
          <default>true</default>
        </entry>
        <entry name="ResetMouseOnLeave" type="Bool">
          <label>Reset wallpaper mouse to center when cursor moves to another monitor</label>
          <default>true</default>
        </entry>
        <entry name="FreezeInactiveMonitor" type="Bool">
          <label>Deep-freeze monitor after cursor leaves (wakes instantly on return)</label>
          <default>false</default>
        </entry>
        <entry name="InactiveFreezeDelaySec" type="Int">
          <label>Delay in seconds before deep-freezing an inactive monitor</label>
          <default>2</default>
        </entry>
        <entry name="UseSnapshotCache" type="Bool">
          <label>Enable zero-black-screen continuity shield (boot, pause, lock, hibernate, reload)</label>
          <default>true</default>
        </entry>
        <entry name="VirtualTimeContinuity" type="Bool">
          <label>Freeze virtual animation clock while paused (seamless physics/shader resume)</label>
          <default>true</default>
        </entry>
      </group>
    </kcfg>
  '';

  configQml = pkgs.writeText "config.qml" ''
    import QtQuick
    import QtQuick.Controls as QQC2
    import QtQuick.Dialogs
    import QtQuick.Layouts
    import org.kde.kirigami as Kirigami
    import "./WallpaperInput"

    Kirigami.FormLayout {
        id: configRoot

        property string cfg_Url
        property bool cfg_InjectOfflineAssets
        property bool cfg_AutoReloadOnModify
        property bool cfg_SmartPause
        property bool cfg_PauseOnMaximized
        property bool cfg_PauseOnTiledCoverage
        property bool cfg_PauseOnPowerSave
        property bool cfg_InteractiveMouse
        property bool cfg_TrackOverWindows
        property bool cfg_IndependentScreenMouse
        property bool cfg_ResetMouseOnLeave
        property bool cfg_FreezeInactiveMonitor
        property int cfg_InactiveFreezeDelaySec
        property bool cfg_UseSnapshotCache
        property bool cfg_VirtualTimeContinuity

        WallpaperSettingsHelper {
            id: settingsHelper
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Wallpaper Source"
        }

        RowLayout {
            Kirigami.FormData.label: "HTML / WebGL URL:"
            Layout.fillWidth: true

            QQC2.TextField {
                id: urlField
                Layout.fillWidth: true
                text: configRoot.cfg_Url
                placeholderText: "file:///path/to/wallpaper.html"
                onTextEdited: configRoot.cfg_Url = text
            }

            QQC2.Button {
                icon.name: "document-open"
                text: "Browse..."
                onClicked: fileDialog.open()
            }

            QQC2.Button {
                icon.name: "view-refresh"
                text: "Reload"
                QQC2.ToolTip.visible: hovered
                QQC2.ToolTip.text: "Reload active wallpaper immediately"
                onClicked: settingsHelper.triggerManualReload()
            }
        }

        QQC2.CheckBox {
            text: "Provide offline /nix/store Three.js & official Tux.svg assets to local HTML files"
            checked: configRoot.cfg_InjectOfflineAssets
            onToggled: configRoot.cfg_InjectOfflineAssets = checked
        }

        QQC2.CheckBox {
            text: "Live hot-reload automatically when the local .html file is saved"
            checked: configRoot.cfg_AutoReloadOnModify
            onToggled: configRoot.cfg_AutoReloadOnModify = checked
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Smart Pause & Power"
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "Window Occlusion:"
            text: "Freeze WebGL rendering when a fullscreen window covers this monitor"
            checked: configRoot.cfg_SmartPause
            onToggled: configRoot.cfg_SmartPause = checked
        }

        QQC2.CheckBox {
            text: "Also freeze when any window is maximized on this monitor"
            enabled: configRoot.cfg_SmartPause
            checked: configRoot.cfg_PauseOnMaximized
            onToggled: configRoot.cfg_PauseOnMaximized = checked
        }

        QQC2.CheckBox {
            text: "Also freeze when tiled or floating windows cover ≥90% of this monitor"
            enabled: configRoot.cfg_SmartPause
            checked: configRoot.cfg_PauseOnTiledCoverage
            onToggled: configRoot.cfg_PauseOnTiledCoverage = checked
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "System Power:"
            text: "Auto-pause on Power Save profile and Screen Lock (Meta+L)"
            checked: configRoot.cfg_PauseOnPowerSave
            onToggled: configRoot.cfg_PauseOnPowerSave = checked
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Mouse & Multi-Monitor Interactivity"
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "Input Bridge:"
            text: "Enable mouse hover, left-click, file-drag, and scrollwheel interactivity"
            checked: configRoot.cfg_InteractiveMouse
            onToggled: configRoot.cfg_InteractiveMouse = checked
        }

        QQC2.CheckBox {
            text: "Track cursor over and while dragging floating windows (KWin Wayland bridge)"
            enabled: configRoot.cfg_InteractiveMouse
            checked: configRoot.cfg_TrackOverWindows
            onToggled: configRoot.cfg_TrackOverWindows = checked
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "Multi-Monitor:"
            text: "Keep mouse tracking independent per monitor"
            enabled: configRoot.cfg_InteractiveMouse
            checked: configRoot.cfg_IndependentScreenMouse
            onToggled: configRoot.cfg_IndependentScreenMouse = checked
        }

        QQC2.CheckBox {
            text: "Reset wallpaper cursor to screen center when moving to another monitor"
            enabled: configRoot.cfg_InteractiveMouse
            checked: configRoot.cfg_ResetMouseOnLeave
            onToggled: configRoot.cfg_ResetMouseOnLeave = checked
        }

        RowLayout {
            enabled: configRoot.cfg_InteractiveMouse && configRoot.cfg_IndependentScreenMouse
            spacing: Kirigami.Units.smallSpacing

            QQC2.CheckBox {
                text: "Deep-freeze inactive monitor after"
                checked: configRoot.cfg_FreezeInactiveMonitor
                onToggled: configRoot.cfg_FreezeInactiveMonitor = checked
            }

            QQC2.SpinBox {
                from: 1
                to: 30
                stepSize: 1
                enabled: configRoot.cfg_FreezeInactiveMonitor
                value: configRoot.cfg_InactiveFreezeDelaySec > 0 ? configRoot.cfg_InactiveFreezeDelaySec : 2
                onValueModified: configRoot.cfg_InactiveFreezeDelaySec = value
            }

            QQC2.Label {
                text: "s (wakes instantly on return)"
                opacity: configRoot.cfg_FreezeInactiveMonitor ? 1.0 : 0.6
            }
        }

        Kirigami.Separator {
            Kirigami.FormData.isSection: true
            Kirigami.FormData.label: "Continuity & Cache"
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "Frame Shield:"
            text: "Enable lossless continuity shield (zero black screen on boot, pause, lock, hibernate & reload)"
            checked: configRoot.cfg_UseSnapshotCache
            onToggled: configRoot.cfg_UseSnapshotCache = checked
        }

        QQC2.CheckBox {
            Kirigami.FormData.label: "Animation Clock:"
            text: "Freeze virtual animation clock while paused (seamless physics/shaders; disable for real-time clocks)"
            checked: configRoot.cfg_VirtualTimeContinuity
            onToggled: configRoot.cfg_VirtualTimeContinuity = checked
        }

        RowLayout {
            Kirigami.FormData.label: "Disk Cache:"
            spacing: Kirigami.Units.mediumSpacing

            QQC2.Label {
                id: cacheSummaryLabel
                text: settingsHelper.cacheSummary()
                opacity: 0.75
            }

            QQC2.Button {
                icon.name: "edit-clear"
                text: "Clear Cache"
                onClicked: {
                    settingsHelper.clearDiskCache();
                    cacheSummaryLabel.text = settingsHelper.cacheSummary();
                }
            }
        }

        FileDialog {
            id: fileDialog
            title: "Select HTML/WebGL Wallpaper File"
            nameFilters: ["HTML files (*.html *.htm)", "All files (*)"]
            onAccepted: {
                configRoot.cfg_Url = selectedFile.toString();
                urlField.text = configRoot.cfg_Url;
            }
        }
    }
  '';

  mainQml = pkgs.writeText "main.qml" ''
    import QtQuick
    import QtQuick.Window
    import QtWebEngine
    import org.kde.plasma.plasmoid
    import org.kde.taskmanager as TaskManager
    import "./WallpaperInput"

    WallpaperItem {
        id: root

        readonly property string offlineThreeUrl: "file://${threeJsLib}"
        readonly property string offlineTuxUrl: "file://${tuxSvgLib}"
        readonly property string pluginBaseDir: "/run/current-system/sw/share/plasma/wallpapers/org.nixos.webglwallpaper"

        readonly property string configuredUrl: root.configuration.Url || "${defaultWallpaperUrl}"
        readonly property bool injectOfflineAssets: root.configuration.InjectOfflineAssets !== undefined ? root.configuration.InjectOfflineAssets : true
        readonly property bool autoReloadOnModify: root.configuration.AutoReloadOnModify !== undefined ? root.configuration.AutoReloadOnModify : true
        readonly property bool smartPauseEnabled: root.configuration.SmartPause !== undefined ? root.configuration.SmartPause : true
        readonly property bool pauseOnMaximized: root.configuration.PauseOnMaximized !== undefined ? root.configuration.PauseOnMaximized : true
        readonly property bool pauseOnTiledCoverage: root.configuration.PauseOnTiledCoverage !== undefined ? root.configuration.PauseOnTiledCoverage : true
        readonly property bool pauseOnPowerSave: root.configuration.PauseOnPowerSave !== undefined ? root.configuration.PauseOnPowerSave : true
        readonly property bool interactiveMouse: root.configuration.InteractiveMouse !== undefined ? root.configuration.InteractiveMouse : true
        readonly property bool trackOverWindows: root.configuration.TrackOverWindows !== undefined ? root.configuration.TrackOverWindows : true
        readonly property bool independentScreenMouse: root.configuration.IndependentScreenMouse !== undefined ? root.configuration.IndependentScreenMouse : true
        readonly property bool resetMouseOnLeave: root.configuration.ResetMouseOnLeave !== undefined ? root.configuration.ResetMouseOnLeave : true
        readonly property bool freezeInactiveMonitor: root.configuration.FreezeInactiveMonitor !== undefined ? root.configuration.FreezeInactiveMonitor : false
        readonly property int inactiveFreezeDelayMs: Math.max(500, (root.configuration.InactiveFreezeDelaySec !== undefined ? root.configuration.InactiveFreezeDelaySec : 2) * 1000)
        readonly property bool useSnapshotCache: root.configuration.UseSnapshotCache !== undefined ? root.configuration.UseSnapshotCache : true
        readonly property bool virtualTimeContinuity: root.configuration.VirtualTimeContinuity !== undefined ? root.configuration.VirtualTimeContinuity : true

        property bool isPaused: false
        property bool surfacePurgeShieldActive: false
        property bool inactiveMonitorSettled: false
        property bool pageReady: false
        property bool webviewPainted: false

        readonly property bool shouldShowShield: root.useSnapshotCache &&
                                                 inputBridge.hasSnapshot &&
                                                 (!root.webviewPainted || root.surfacePurgeShieldActive || inputBridge.systemSleeping || inputBridge.screenLocked)

        function buildEffectiveUrl(rawUrl) {
            if (!rawUrl) return "";
            if (!root.injectOfflineAssets || rawUrl.indexOf("file://") !== 0) {
                return rawUrl;
            }
            const hashIdx = rawUrl.indexOf("#");
            const baseAndQuery = hashIdx >= 0 ? rawUrl.slice(0, hashIdx) : rawUrl;
            const hashPart = hashIdx >= 0 ? rawUrl.slice(hashIdx) : "";
            const qIdx = baseAndQuery.indexOf("?");
            const queryStr = qIdx >= 0 ? baseAndQuery.slice(qIdx + 1) : "";

            const additions = [];
            if (!/(^|&)three=/.test(queryStr)) {
                additions.push("three=" + encodeURIComponent(root.offlineThreeUrl));
            }
            if (!/(^|&)tux=/.test(queryStr)) {
                additions.push("tux=" + encodeURIComponent(root.offlineTuxUrl));
            }
            if (additions.length === 0) {
                return rawUrl;
            }
            const sep = qIdx >= 0 ? (queryStr.length > 0 ? "&" : "") : "?";
            return baseAndQuery + sep + additions.join("&") + hashPart;
        }

        readonly property string effectiveUrl: root.buildEffectiveUrl(root.configuredUrl)

        onEffectiveUrlChanged: {
            root.webviewPainted = false;
            root.pageReady = false;
            root.surfacePurgeShieldActive = true;
            inputBridge.resetNativeHoverState();
        }

        onShouldShowShieldChanged: {
            shieldFadeAnim.stop();
            if (root.shouldShowShield) {
                snapshotPlaceholder.opacity = 1.0;
            } else {
                shieldFadeAnim.start();
            }
        }

        onVirtualTimeContinuityChanged: root.syncVirtualTimeMode()
        onPauseOnPowerSaveChanged: pauseEvalTimer.restart()
        onSmartPauseEnabledChanged: pauseEvalTimer.restart()
        onPauseOnMaximizedChanged: pauseEvalTimer.restart()
        onPauseOnTiledCoverageChanged: pauseEvalTimer.restart()
        onFreezeInactiveMonitorChanged: {
            if (!root.freezeInactiveMonitor) {
                inactiveMonitorSettleTimer.stop();
                root.inactiveMonitorSettled = false;
            } else if (!inputBridge.cursorInsideScreen) {
                inactiveMonitorSettleTimer.restart();
            }
            pauseEvalTimer.restart();
        }

        function syncVirtualTimeMode() {
            if (!root.pageReady) return;
            webview.runJavaScript(
                "window.__setVirtualTimeContinuity && window.__setVirtualTimeContinuity(" +
                (root.virtualTimeContinuity ? "true" : "false") + ");"
            );
        }

        function currentGrabSize() {
            const dpr = (root.Window.window && root.Window.window.devicePixelRatio > 0)
                ? root.Window.window.devicePixelRatio
                : 1.0;
            return Qt.size(
                Math.max(64, Math.round(webview.width * dpr)),
                Math.max(64, Math.round(webview.height * dpr))
            );
        }

        function captureSnapshotNow(onDone) {
            if (!root.useSnapshotCache || !root.pageReady || !root.webviewPainted) {
                if (onDone) onDone(false);
                return;
            }
            webview.grabToImage(function(result) {
                let ok = false;
                if (result && result.image) {
                    ok = inputBridge.storeSnapshot(result.image);
                }
                if (onDone) onDone(ok);
            }, root.currentGrabSize());
        }

        function verifyLiveRenderAndReveal(forceResize) {
            if (!root.pageReady || root.isPaused || inputBridge.systemSleeping || inputBridge.screenLocked) {
                return;
            }
            webview.lifecycleState = WebEngineView.LifecycleState.Active;
            const flagStr = forceResize ? "true" : "false";
            webview.runJavaScript(
                "window.__wallpaperResumeAndVerify ? window.__wallpaperResumeAndVerify(" + flagStr + ") : \"ready\"",
                function(status) {
                    if (status === "reload") {
                        root.webviewPainted = false;
                        root.surfacePurgeShieldActive = true;
                        webview.reload();
                    } else {
                        resumeFramePollTimer.attempts = 0;
                        resumeFramePollTimer.restart();
                    }
                }
            );
        }

        Timer {
            id: resumeFramePollTimer
            property int attempts: 0
            interval: 45
            repeat: true
            onTriggered: {
                if (root.isPaused || inputBridge.systemSleeping || inputBridge.screenLocked || !root.pageReady) {
                    resumeFramePollTimer.stop();
                    return;
                }
                resumeFramePollTimer.attempts += 1;
                webview.runJavaScript("Boolean(window.__resumeFramesPainted)", function(painted) {
                    if (painted || resumeFramePollTimer.attempts >= 10) {
                        resumeFramePollTimer.stop();
                        if (!root.isPaused && !inputBridge.systemSleeping && !inputBridge.screenLocked) {
                            root.webviewPainted = true;
                            root.surfacePurgeShieldActive = false;
                            initialSnapshotTimer.restart();
                        }
                    }
                });
            }
        }

        Timer {
            id: initialSnapshotTimer
            interval: 1000
            repeat: false
            onTriggered: {
                if (!root.isPaused && root.webviewPainted) {
                    root.captureSnapshotNow(null);
                }
            }
        }

        Timer {
            id: inactiveMonitorSettleTimer
            interval: root.inactiveFreezeDelayMs
            repeat: false
            onTriggered: {
                if (root.freezeInactiveMonitor && !inputBridge.cursorInsideScreen) {
                    root.inactiveMonitorSettled = true;
                    root.evaluateSmartPause();
                }
            }
        }

        function effectiveTasksScreenGeometry() {
            const g = inputBridge.windowScreenGeometry;
            if (g && g.width > 0 && g.height > 0) {
                return g;
            }
            if (root.width > 0 && root.height > 0) {
                return Qt.rect(0, 0, root.width, root.height);
            }
            return Qt.rect(0, 0, 1920, 1080);
        }

        TaskManager.TasksModel {
            id: tasksModel
            filterByScreen: true
            screenGeometry: root.effectiveTasksScreenGeometry()
            filterByActivity: true
            activity: activityInfo.currentActivity
            filterByVirtualDesktop: true
            virtualDesktop: virtualDesktopInfo.currentDesktop

            onDataChanged: function(topLeft, bottomRight, roles) {
                if (!roles || roles.length === 0 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.IsFullScreen) !== -1 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.IsMaximized) !== -1 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.IsMinimized) !== -1 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.IsHidden) !== -1 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.IsGroupParent) !== -1 ||
                    roles.indexOf(TaskManager.AbstractTasksModel.Geometry) !== -1) {
                    pauseEvalTimer.restart();
                }
            }
            onRowsInserted: pauseEvalTimer.restart()
            onRowsRemoved: pauseEvalTimer.restart()
            onModelReset: pauseEvalTimer.restart()
        }

        TaskManager.VirtualDesktopInfo {
            id: virtualDesktopInfo
            onCurrentDesktopChanged: pauseEvalTimer.restart()
        }

        TaskManager.ActivityInfo {
            id: activityInfo
            onCurrentActivityChanged: pauseEvalTimer.restart()
        }

        Timer {
            id: pauseEvalTimer
            interval: 80
            repeat: false
            onTriggered: root.evaluateSmartPause()
        }

        function isScreenCoveredByTiledWindows(rects, sRect) {
            if (!sRect || sRect.width <= 0 || sRect.height <= 0 || rects.length === 0) {
                return false;
            }
            const cols = 12;
            const rows = 8;
            const totalCells = cols * rows;
            const cellW = sRect.width / cols;
            const cellH = sRect.height / rows;
            let coveredCells = 0;

            for (let r = 0; r < rows; r++) {
                const cy = sRect.y + (r + 0.5) * cellH;
                for (let c = 0; c < cols; c++) {
                    const cx = sRect.x + (c + 0.5) * cellW;
                    for (let i = 0; i < rects.length; i++) {
                        const w = rects[i];
                        if (cx >= w.x && cx <= (w.x + w.width) && cy >= w.y && cy <= (w.y + w.height)) {
                            coveredCells++;
                            break;
                        }
                    }
                }
            }
            return (coveredCells / totalCells) >= 0.90;
        }

        function inspectTaskIndex(modelIndex, visibleRects, stateOut) {
            if (!modelIndex || !modelIndex.valid) return;

            const isMinimized = Boolean(tasksModel.data(modelIndex, TaskManager.AbstractTasksModel.IsMinimized));
            const isHidden = Boolean(tasksModel.data(modelIndex, TaskManager.AbstractTasksModel.IsHidden));

            if (!isMinimized && !isHidden) {
                const isFullScreen = Boolean(tasksModel.data(modelIndex, TaskManager.AbstractTasksModel.IsFullScreen));
                const isMaximized = Boolean(tasksModel.data(modelIndex, TaskManager.AbstractTasksModel.IsMaximized));

                if (isFullScreen || (root.pauseOnMaximized && isMaximized)) {
                    stateOut.paused = true;
                }

                if (root.pauseOnTiledCoverage) {
                    const geom = tasksModel.data(modelIndex, TaskManager.AbstractTasksModel.Geometry);
                    if (geom && geom.width > 0 && geom.height > 0) {
                        visibleRects.push(geom);
                    }
                }
            }

            const childCount = tasksModel.rowCount(modelIndex);
            for (let c = 0; c < childCount; c++) {
                const childIdx = tasksModel.index(c, 0, modelIndex);
                root.inspectTaskIndex(childIdx, visibleRects, stateOut);
                if (stateOut.paused) break;
            }
        }

        function evaluateSmartPause() {
            if (inputBridge.systemSleeping ||
                (root.pauseOnPowerSave && (inputBridge.screenLocked || inputBridge.powerSaverActive))) {
                root.setWallpaperPaused(true);
                return;
            }

            if (root.freezeInactiveMonitor && root.inactiveMonitorSettled && !inputBridge.cursorInsideScreen) {
                root.setWallpaperPaused(true);
                return;
            }

            if (!root.smartPauseEnabled) {
                root.setWallpaperPaused(false);
                return;
            }

            const count = tasksModel.count;
            const visibleRects = [];
            const stateOut = { paused: false };

            for (let i = 0; i < count; i++) {
                const idx = tasksModel.index(i, 0);
                root.inspectTaskIndex(idx, visibleRects, stateOut);
                if (stateOut.paused) break;
            }

            let shouldPause = stateOut.paused;
            if (!shouldPause && root.pauseOnTiledCoverage && visibleRects.length >= 2) {
                shouldPause = root.isScreenCoveredByTiledWindows(visibleRects, root.effectiveTasksScreenGeometry());
            }

            root.setWallpaperPaused(shouldPause);
        }

        function setWallpaperPaused(pauseState) {
            if (root.isPaused === pauseState) return;
            root.isPaused = pauseState;

            if (pauseState) {
                resumeFramePollTimer.stop();
                grabAfterPauseTimer.stop();
                freezeDelayTimer.stop();
                pauseFallbackTimer.stop();

                if (!root.pageReady) {
                    root.surfacePurgeShieldActive = true;
                    freezeDelayTimer.restart();
                    return;
                }

                webview.runJavaScript("window.__wallpaperSetPaused && window.__wallpaperSetPaused(true);", function() {
                    if (!root.isPaused) return;
                    if (root.useSnapshotCache && root.webviewPainted) {
                        grabAfterPauseTimer.restart();
                    } else {
                        root.surfacePurgeShieldActive = true;
                        freezeDelayTimer.restart();
                    }
                });
                pauseFallbackTimer.restart();
            } else {
                pauseFallbackTimer.stop();
                grabAfterPauseTimer.stop();
                freezeDelayTimer.stop();
                webview.lifecycleState = WebEngineView.LifecycleState.Active;
                root.verifyLiveRenderAndReveal(false);
            }
        }

        Timer {
            id: grabAfterPauseTimer
            interval: 16
            repeat: false
            onTriggered: {
                if (!root.isPaused) return;
                root.captureSnapshotNow(function() {
                    pauseFallbackTimer.stop();
                    if (root.isPaused) {
                        root.surfacePurgeShieldActive = true;
                        freezeDelayTimer.restart();
                    }
                });
            }
        }

        Timer {
            id: pauseFallbackTimer
            interval: 450
            repeat: false
            onTriggered: {
                if (root.isPaused) {
                    root.surfacePurgeShieldActive = true;
                    freezeDelayTimer.restart();
                }
            }
        }

        Timer {
            id: freezeDelayTimer
            interval: 60
            repeat: false
            onTriggered: {
                if (root.isPaused) {
                    webview.lifecycleState = WebEngineView.LifecycleState.Frozen;
                }
            }
        }

        WebEngineView {
            id: webview
            anchors.fill: parent
            url: root.effectiveUrl
            backgroundColor: "transparent"

            settings.accelerated2dCanvasEnabled: true
            settings.webGLEnabled: true
            settings.localContentCanAccessRemoteUrls: true
            settings.localContentCanAccessFileUrls: true
            settings.localStorageEnabled: true
            settings.showScrollBars: false

            onContextMenuRequested: function(request) {
                request.accepted = true;
            }

            onRenderProcessTerminated: function(terminationStatus, exitCode) {
                root.webviewPainted = false;
                root.surfacePurgeShieldActive = true;
                if (!root.isPaused && !inputBridge.systemSleeping) {
                    webview.reload();
                }
            }

            onLoadingChanged: function(loadRequest) {
                if (loadRequest.status === WebEngineView.LoadStartedStatus) {
                    root.webviewPainted = false;
                    root.pageReady = false;
                    inputBridge.resetNativeHoverState();
                } else if (loadRequest.status === WebEngineView.LoadSucceededStatus) {
                    const bridgeSrc = inputBridge.readTextFile(root.pluginBaseDir + "/contents/code/wallpaper-bridge.js");
                    if (bridgeSrc && bridgeSrc.length > 0) {
                        webview.runJavaScript(bridgeSrc, function() {
                            root.pageReady = true;
                            root.syncVirtualTimeMode();
                            root.evaluateSmartPause();
                            if (!root.isPaused && !inputBridge.systemSleeping && !inputBridge.screenLocked) {
                                root.verifyLiveRenderAndReveal(false);
                            } else {
                                root.surfacePurgeShieldActive = true;
                            }
                        });
                    } else {
                        root.pageReady = true;
                        root.evaluateSmartPause();
                    }
                }
            }
        }

        Image {
            id: snapshotPlaceholder
            anchors.fill: parent
            z: 10
            source: (root.useSnapshotCache && inputBridge.hasSnapshot) ? inputBridge.snapshotUrl : ""
            cache: false
            asynchronous: false
            smooth: false
            fillMode: Image.Stretch
            opacity: 0.0
            visible: opacity > 0.005

            Component.onCompleted: {
                opacity = root.shouldShowShield ? 1.0 : 0.0;
            }

            NumberAnimation {
                id: shieldFadeAnim
                target: snapshotPlaceholder
                property: "opacity"
                to: 0.0
                duration: 140
                easing.type: Easing.OutCubic
            }
        }

        WallpaperInputBridge {
            id: inputBridge
            targetWindow: root.Window.window
            webView: webview
            active: root.interactiveMouse && !root.isPaused && root.pageReady
            kwinMonitorActive: root.interactiveMouse &&
                               !inputBridge.systemSleeping &&
                               !(root.pauseOnPowerSave && (inputBridge.screenLocked || inputBridge.powerSaverActive)) &&
                               (root.trackOverWindows || root.resetMouseOnLeave || root.freezeInactiveMonitor)
            trackOverWindows: root.trackOverWindows
            independentScreenMouse: root.independentScreenMouse
            resetMouseOnLeave: root.resetMouseOnLeave
            watchedFileUrl: root.configuredUrl
            watchFileChanges: root.autoReloadOnModify
            kwinScriptPath: root.pluginBaseDir + "/contents/code/kwin-cursor-bridge.js"

            onWindowScreenGeometryChanged: pauseEvalTimer.restart()
            onPowerSaverActiveChanged: pauseEvalTimer.restart()

            onScreenLockedChanged: {
                if (inputBridge.screenLocked) {
                    root.surfacePurgeShieldActive = true;
                    root.evaluateSmartPause();
                } else {
                    root.evaluateSmartPause();
                    if (!root.isPaused && !inputBridge.systemSleeping) {
                        root.verifyLiveRenderAndReveal(false);
                    }
                }
            }

            onSystemSleepingChanged: {
                if (inputBridge.systemSleeping) {
                    root.webviewPainted = false;
                    root.surfacePurgeShieldActive = true;
                }
                pauseEvalTimer.restart();
            }

            onSystemResumed: {
                root.webviewPainted = false;
                root.surfacePurgeShieldActive = true;
                root.evaluateSmartPause();
                if (!root.isPaused && !inputBridge.screenLocked) {
                    root.verifyLiveRenderAndReveal(true);
                }
            }

            onManualReloadRequested: {
                root.captureSnapshotNow(function() {
                    root.webviewPainted = false;
                    root.surfacePurgeShieldActive = true;
                    webview.reload();
                });
            }

            onWatchedFileModified: {
                root.captureSnapshotNow(function() {
                    root.webviewPainted = false;
                    root.surfacePurgeShieldActive = true;
                    webview.reload();
                });
            }

            onCursorInsideScreenChanged: {
                if (inputBridge.cursorInsideScreen) {
                    inactiveMonitorSettleTimer.stop();
                    if (root.inactiveMonitorSettled) {
                        root.inactiveMonitorSettled = false;
                        root.evaluateSmartPause();
                    }
                } else if (root.freezeInactiveMonitor) {
                    inactiveMonitorSettleTimer.restart();
                }
            }

            onProbeNativeHover: {
                webview.runJavaScript("Boolean(window.__lastTrustedMove && window.__lastTrustedMove > 0)", function(verified) {
                    if (verified) {
                        inputBridge.confirmNativeHoverWorking();
                    }
                });
            }

            onCursorMoved: function(x, y) {
                webview.runJavaScript("window.__wM&&__wM(" + x + "," + y + ");");
            }

            onCursorResetToCenter: function() {
                webview.runJavaScript("window.__wallpaperInput&&__wallpaperInput(\"center\",0,0,0,0);");
            }

            onMousePressed: function(x, y) {
                webview.runJavaScript("window.__wallpaperInput&&__wallpaperInput(\"down\"," + x + "," + y + ",0,0);");
            }

            onMouseReleased: function(x, y) {
                webview.runJavaScript("window.__wallpaperInput&&__wallpaperInput(\"up\"," + x + "," + y + ",0,0);");
            }

            onWheelScrolled: function(x, y, dx, dy) {
                webview.runJavaScript("window.__wallpaperInput&&__wallpaperInput(\"wheel\"," + x + "," + y + "," + dx + "," + dy + ");");
            }
        }
    }
  '';

  declarativeWebWallpaperPlugin = pkgs.stdenv.mkDerivation {
    pname = "plasma6-webwallpaper-declarative";
    version = "3.0.0";

    dontUnpack = true;
    dontConfigure = true;
    dontWrapQtApps = true;

    nativeBuildInputs = with pkgs; [
      cmake
      ninja
      kdePackages.qtbase
      kdePackages.qtdeclarative
    ];

    buildInputs = with pkgs; [
      kdePackages.qtbase
      kdePackages.qtdeclarative
    ];

    buildPhase = ''
      mkdir -p src build
      cp ${cmakeLists} src/CMakeLists.txt
      cp ${wallpaperInputCpp} src/wallpaperinput.cpp

      cmake -S src -B build -GNinja -DCMAKE_BUILD_TYPE=Release
      ninja -C build
    '';

    installPhase = ''
      pkgDir="$out/share/plasma/wallpapers/org.nixos.webglwallpaper"
      mkdir -p \
        "$pkgDir/contents/ui/WallpaperInput" \
        "$pkgDir/contents/config" \
        "$pkgDir/contents/code"

      cp build/libwallpaperinputplugin.so "$pkgDir/contents/ui/WallpaperInput/"
      cat << 'EOF' > "$pkgDir/contents/ui/WallpaperInput/qmldir"
      module WallpaperInput
      plugin wallpaperinputplugin
      classname WallpaperInputPlugin
      EOF

      cp ${kwinCursorScript} "$pkgDir/contents/code/kwin-cursor-bridge.js"
      cp ${browserBridgeJs} "$pkgDir/contents/code/wallpaper-bridge.js"
      cp ${metadataJson} "$pkgDir/metadata.json"
      cp ${configMainXml} "$pkgDir/contents/config/main.xml"
      cp ${configQml} "$pkgDir/contents/ui/config.qml"
      cp ${mainQml} "$pkgDir/contents/ui/main.qml"
    '';
  };
in
{
  environment.systemPackages = with pkgs; [
    kdePackages.qtwebengine
    declarativeWebWallpaperPlugin
  ];

  environment.sessionVariables = {
    QTWEBENGINE_CHROMIUM_FLAGS = lib.mkDefault "--ignore-gpu-blocklist --enable-gpu-rasterization --enable-webgl --enable-zero-copy --canvas-oop-rasterization --allow-file-access-from-files";
  };
}
