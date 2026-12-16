# Copyright (C) 2026 realskk
# SPDX-License-Identifier: GPL-2.0-or-later
"""通常の標準Wnn RPC接続。明示した接続検証器/補助/対象だけを使用する。"""
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import tempfile
import time


class Wire:
    def __init__(self,endpoint,writer,*,private_test=False,cancel=lambda:None):
        if not re.fullmatch(r'127\.0\.0\.1:[0-9]{1,5}',endpoint):
            raise ValueError('Explicit local endpoint required')
        offset=int(endpoint.split(':')[1])
        if (private_test and not 26879<=offset<=43262) or (not private_test and offset!=0):
            raise ValueError('Endpoint scope differs')
        if (set(writer)!={'host','tag'} or not re.fullmatch('[a-zA-Z0-9]{1,31}',writer['tag'])
                or not re.fullmatch('[a-zA-Z0-9]{1,15}',writer['host'])):
            raise ValueError('Bounded writer identity required')
        self.cancel=cancel
        self.deadline=time.monotonic()+10
        self.socket=socket.socket()
        self.socket.settimeout(3)
        try:
            cancel()
            self.socket.connect(('127.0.0.1',22273+offset))
            self.socket.setsockopt(socket.IPPROTO_TCP,socket.TCP_NODELAY,1)
            self.send(struct.pack('!ii',1,0x4003)+writer['host'].encode()+b'\0'+writer['tag'].encode()+b'\0')
            if self.integer()!=0:
                raise OSError('Wnn OPEN rejected')
        except BaseException:
            self.close()
            raise

    def send(self,data):
        view=memoryview(data);deadline=min(time.monotonic()+3,self.deadline)
        while view:
            self.cancel()
            if time.monotonic()>=deadline:
                raise TimeoutError('Wnn send deadline')
            _,ready,_=select.select([], [self.socket], [], min(.1,max(0,deadline-time.monotonic())))
            if ready:
                sent=self.socket.send(view)
                if not sent:raise ConnectionError('Wnn EOF')
                view=view[sent:]

    def data(self,count):
        result=bytearray();deadline=min(time.monotonic()+3,self.deadline)
        while len(result)<count:
            self.cancel()
            if time.monotonic()>=deadline:
                raise TimeoutError('Wnn response deadline')
            ready,_,_=select.select([self.socket], [], [], min(.1,max(0,deadline-time.monotonic())))
            if ready:
                part=self.socket.recv(count-len(result))
                if not part:raise ConnectionError('Wnn EOF')
                result.extend(part)
        return bytes(result)

    def integer(self):return struct.unpack('!i',self.data(4))[0]

    def string(self):
        value=bytearray()
        for _ in range(64):
            char=self.data(1)
            if char==b'\0':return value.decode('ascii')
            value.extend(char)
        raise ValueError('Oversized Wnn client identity')

    def attach(self,name,env_id):
        if not re.fullmatch('[a-zA-Z0-9-]{1,31}',name) or type(env_id) is not int or env_id<0:
            raise ValueError('Existing named environment required')
        self.send(struct.pack('!i',7)+name.encode()+b'\0')
        if self.integer()!=1:raise OSError('Existing environment missing')
        self.send(struct.pack('!i',5)+name.encode()+b'\0')
        if self.integer()!=env_id:raise OSError('Environment ID changed')

    def who(self):
        self.send(struct.pack('!i',0x53));count=self.integer()
        if not 1<=count<=1024:raise ValueError('Wnn client table bound')
        result=[]
        for _ in range(count):
            fd=self.integer();user=self.string();host=self.string();self.data(128)
            result.append(dict(fd=fd,user=user,host=host))
        return result

    def close(self):self.socket.close()


class Transport:
    def __init__(self,selection,helper,scanner,validate,*,private_test=False,cancel=lambda:None):
        required={'endpoint','environment','env','dic','body_id','hindo_id','count','catalog_size','body','frequency'}
        if set(selection)!=required:
            raise ValueError('Exact verified dictionary selection required')
        self.selection=dict(selection);self.helper=str(helper);self.scanner=str(scanner)
        self.check=validate;self.private_test=private_test;self.cancel=cancel;self.writer=None
        self.snapshot_filter=None
        for key in ('env','dic','body_id','hindo_id','count','catalog_size'):
            if type(selection[key]) is not int or selection[key]<0:
                raise ValueError('Bounded selected IDs required')
        if not 0<selection['count']<=10000000 or not 0<selection['catalog_size']<=64:
            raise ValueError('Selected count differs')
        if (not private_test and (selection['endpoint']!='127.0.0.1:0' or selection['environment'] not in ('skk','skkR'))):
            raise ValueError('Production local environment required')
        if private_test and (selection['environment']!='standard-a' or not re.fullmatch(r'127\.0\.0\.1:(?:[0-9]{5})',selection['endpoint'])):
            raise ValueError('Private test environment required')

    def _helper(self,operation,output=None):
        s=self.selection
        command=[self.helper,s['endpoint'],s['environment']]
        for key in ('env','dic','body_id','hindo_id','count','catalog_size','body','frequency'):
            command.append(str(s[key]))
        command.append(operation)
        if output is not None:command.append(str(output))
        process=subprocess.Popen(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        try:
            deadline=time.monotonic()+35
            while True:
                self.cancel()
                try:
                    out,err=process.communicate(timeout=.1)
                    break
                except subprocess.TimeoutExpired:
                    if time.monotonic()>=deadline:raise TimeoutError('Snapshot helper deadline')
            if len(out)>4096 or len(err)>8192:
                raise OSError('Snapshot helper output exceeds bound')
            if process.returncode:
                detail=err.decode('ascii',errors='replace').strip()[:512]
                raise OSError('Snapshot helper failed: '+detail)
            result=json.loads(out)
            expected=dict(inspected=True,saved=operation=='snapshot',received=operation=='snapshot')
            if result!=expected:raise OSError('Snapshot helper response differs')
            return result
        finally:
            if process.poll() is None:
                process.kill();process.wait(timeout=3)
            process.stdout.close();process.stderr.close()

    def event(self,name):
        pass

    def validate(self):
        self.cancel();self.check();self._helper('inspect')

    def open_writer(self,writer):
        self.validate()
        self.writer=Wire(self.selection['endpoint'],writer,private_test=self.private_test,cancel=self.cancel)
        try:
            self.writer.attach(self.selection['environment'],self.selection['env'])
        except BaseException:
            self.close_writer();raise
        return writer

    def write_once(self,plan):
        return self._write(plan, allow_disable=False)

    def write_control_once(self,plan):
        return self._write(plan, allow_disable=True)

    def _write(self,plan,*,allow_disable):
        if self.writer is None:raise ValueError('Acknowledged writer required')
        if (type(plan.get('serial')) is not int or not 0<=plan['serial']<self.selection['count']
                or type(plan.get('frequency')) is not int or not (-1 if allow_disable else 0)<=plan['frequency']<=2147483647):
            raise ValueError('Bounded absolute frequency required')
        self.validate()
        s=self.selection
        # IMA=-2 (NOP)。増分加算ではなく標準の絶対値を一回だけ送る。
        self.writer.send(struct.pack('!iiiiii',0x18,s['env'],s['dic'],plan['serial'],-2,plan['frequency']))
        self.event('write-sent')
        if self.writer.integer()<0:raise OSError('Wnn HINDO_SET rejected')

    def close_writer(self):
        if self.writer is not None:
            self.writer.close();self.writer=None

    def old_absent(self,writer):
        self.validate()
        observer=Wire(self.selection['endpoint'],dict(tag='o'+os.urandom(10).hex(),host='wnnsync'),private_test=self.private_test,cancel=self.cancel)
        try:
            return not any(row['user']==writer['tag'] and row['host']==writer['host'] for row in observer.who())
        finally:
            observer.close()

    def snapshot_to(self,raw):
        self.validate()
        self._helper('snapshot',raw)
        self.check();self.cancel()
        return dict(received=True,count=self.selection['count'])

    def saved_frequency(self):
        with tempfile.TemporaryDirectory(prefix='wnn-control-saved-',dir=Path.home()/'tmp/codex') as folder:
            raw=Path(folder)/'frequency.h'
            self.snapshot_to(raw)
            return raw.read_bytes()

    def save_snapshot(self):
        with tempfile.TemporaryDirectory(prefix='wnn-local-saved-',dir=Path.home()/'tmp/codex') as folder:
            raw=Path(folder)/'frequency.h';normal=Path(folder)/'normalized.bin'
            # 外側のprocess/全構成照合を保存取得後にも行う。結果不明なら基準を進めない。
            self.snapshot_to(raw)
            if self.snapshot_filter is not None:
                self.snapshot_filter(raw)
            process=subprocess.run([self.scanner,'scan-changed',self.selection['body'],str(raw),'-',str(normal)],capture_output=True,timeout=35)
            if process.returncode:raise OSError('Saved snapshot normalization failed')
            result=json.loads(process.stdout)
            value=normal.read_bytes()
            if result['count']!=self.selection['count'] or len(value)!=self.selection['count']:
                raise ValueError('Saved snapshot count differs')
            return value
