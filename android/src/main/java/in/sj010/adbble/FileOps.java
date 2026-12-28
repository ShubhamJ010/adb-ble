package in.sj010.adbble;

import java.io.File;

/** Best-effort filesystem operations that consume checked return values. */
public final class FileOps {
    private FileOps() {}

    public static boolean delete(File file) {
        if (file == null) return false;
        if (file.delete()) return true;
        return !file.exists();
    }

    public static boolean mkdirs(File dir) {
        if (dir == null) return false;
        if (dir.isDirectory()) return true;
        return dir.mkdirs() || dir.isDirectory();
    }

    public static boolean setLastModified(File file, long timeMs) {
        if (file == null) return false;
        if (file.setLastModified(timeMs)) return true;
        return file.lastModified() == timeMs;
    }
}
