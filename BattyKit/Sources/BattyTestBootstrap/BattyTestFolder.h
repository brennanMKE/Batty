// BattyTestFolder.h

/// Makes this process's own temporary folder, points every way to ask for one at it, and removes it
/// at exit. Ends the process when it can't, because the tests would then write in the user's
/// temporary folder.
void BattyMoveIntoTestFolder(void);
