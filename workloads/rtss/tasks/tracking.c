#include "common/task.h"
int main(void) {
 const rtss_task task={
  .name="tracking",
  .period_us=100000, .work_ticks=60733476,
  .reads={"objects"}, .num_reads=1,
  .writes="tracks"
 };
 return rtss_run(&task);
}
