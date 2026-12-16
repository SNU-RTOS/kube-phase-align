#include "common/task.h"
int main(void) {
 const rtss_task task={
  .name="perception-fusion",
  .period_us=100000, .work_ticks=28699991,
  .reads={"det2d","det3d"}, .num_reads=2,
  .writes="objects"
 };
 return rtss_run(&task);
}
