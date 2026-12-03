"""Evaluation-only UDP collector; no logging waits in task jobs."""
import argparse,csv,os,socket,struct
p=argparse.ArgumentParser();p.add_argument('--port',type=int,default=9999);p.add_argument('--log-path',default='/app/logs');args=p.parse_args()
os.makedirs(args.log_path,exist_ok=True);writers={}
def emit(name,header,row):
 if name not in writers:
  f=open(os.path.join(args.log_path,name),'w',newline='',buffering=1);w=csv.writer(f);w.writerow(header);writers[name]=(f,w)
 writers[name][1].writerow(row)
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind(('0.0.0.0',args.port));print('RTSS evaluation logger ready',flush=True)
while True:
 packet,_=s.recvfrom(2048)
 if len(packet)!=256:continue
 magic,seq,kind,_=struct.unpack_from('<IIII',packet)
 if magic!=0x52545031:continue
 name=packet[16:48].split(b'\0')[0].decode('ascii','replace')
 if not name or any(c not in 'abcdefghijklmnopqrstuvwxyz0123456789-' for c in name):continue
 if kind==1:
  source,job,arrival,completion,response=struct.unpack_from('<IQddd',packet,48)
  emit('individual_task_'+name+'.csv',['task_name','source_id','task_id','arrival_time_us','completion_time_us','response_time_us'],[name,source,job,f'{arrival:.0f}',f'{completion:.0f}',f'{response:.0f}'])
 elif kind==3:
  source=struct.unpack_from('<I',packet,48)[0];measurement=packet[52:68].split(b'\0')[0].decode('ascii','replace');job,arrival,completion,age=struct.unpack_from('<Qddd',packet,68)
  emit('e2e_source_'+str(source)+'.csv',['task_name','source_id','measurement_type','source_job_sequence','arrival_time_us','completion_time_us','e2e_latency_us'],[name,source,measurement,job,f'{arrival:.0f}',f'{completion:.0f}',f'{age:.0f}'])
