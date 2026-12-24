// Pictures from Windows (a camera's, a screen's) as CoreMedia's: made in camera.m, used in screen.m as well.
#pragma once

struct sow_pictures {
    CVPixelBufferPoolRef pool;
    int width, height;
    OSType kind;
};

CMSampleBufferRef SOWPicture(struct sow_pictures *, const struct capture_read *, int width, int height, OSType kind,
                             CMTime);
