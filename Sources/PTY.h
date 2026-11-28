#include <sys/types.h>
pid_t cw_start(const char *executable, const char *folder, unsigned short cols, unsigned short rows, int shell_mode, int *master);
void cw_resize(int master, unsigned short cols, unsigned short rows);
pid_t cw_start_claude(const char *executable, const char *folder, unsigned short cols, unsigned short rows, const char *session_flag, const char *session_id, int *master);
pid_t cw_start_command(const char *executable, const char *folder, unsigned short cols, unsigned short rows, const char *command, int *master);
