#!/usr/bin/env python3
"""Platform maintenance after all independent tasks are stopped (quiescent namespace)."""
import argparse,json,subprocess,shutil
p=argparse.ArgumentParser();p.add_argument('--namespace',default='rtacc');p.add_argument('--node',default='ava');a=p.parse_args()
K=shutil.which('kubectl') or '/usr/local/bin/kubectl'
def k(*args,input=None):return subprocess.check_output([K,*args],input=input,text=True)
assert not json.loads(k('get','realtimetasks','-n',a.namespace,'-o','json'))['items'],'stop all RealtimeTasks first'
assert not json.loads(k('get','pods','-n',a.namespace,'-l','rtacc.io/managed=true','-o','json'))['items'],'wait for task Pods to exit'
job={'apiVersion':'batch/v1','kind':'Job','metadata':{'generateName':'rtss-channel-clean-','namespace':a.namespace},'spec':{'template':{'spec':{'restartPolicy':'Never','nodeSelector':{'kubernetes.io/hostname':a.node},'containers':[{'name':'cleanup','image':'rtss-shm-init:task-api-v1','args':['--cleanup',a.namespace],'volumeMounts':[{'name':'shm','mountPath':'/channels'}]}],'volumes':[{'name':'shm','persistentVolumeClaim':{'claimName':'rtacc-shm-pvc'}}]}}}}
created=json.loads(k('create','-f','-','-o','json',input=json.dumps(job)));name=created['metadata']['name']
k('wait','job/'+name,'-n',a.namespace,'--for=condition=complete','--timeout=60s');k('delete','job',name,'-n',a.namespace);print('quiescent namespace channels cleaned')
